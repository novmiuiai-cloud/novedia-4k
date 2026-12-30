import Foundation
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import CoreText
import ImageIO
import Metal
import UIKit
import VideoToolbox


enum VideoDynamicRange: Sendable {
    case sdr
    case hdrHLG
    case hdrPQ

    var isHDR: Bool { self != .sdr }

    var logLabel: String {
        switch self {
        case .sdr: return "SDR"
        case .hdrHLG: return "HDR10 HLG"
        case .hdrPQ: return "HDR10 PQ"
        }
    }
}

struct VideoMetadata: Sendable {
    let fileName: String
    let fileSizeMB: Double
    let width: Int
    let height: Int
    let durationSec: Double
    let fps: Double
    let dynamicRange: VideoDynamicRange
}

struct AdaptiveGradeProfile: Sendable {
    let name: String
    let clarityIntensity: Float
    let lumaSharpness: Float
    let highlightAmount: Float
    let shadowAmount: Float
    let curveLow: Double
    let curveHigh: Double
    let vibrance: Float
    let saturation: Float
    let contrast: Float
    let brightness: Float
    let limiterKnee: Float
    let limiterStrength: Float

    var terminalLogLine: String {
        String(
            format: "> [AUTO] Profile: %@ • Vib %.2f • Sat %.2f",
            name,
            Double(vibrance),
            Double(saturation)
        )
    }

    static let balancedDefault = AdaptiveGradeProfile(
        name: "Balanced HD",
        clarityIntensity: 0.15,
        lumaSharpness: 0.28,
        highlightAmount: 0.84,
        shadowAmount: 0.11,
        curveLow: 0.236,
        curveHigh: 0.764,
        vibrance: 0.22,
        saturation: 1.05,
        contrast: 1.03,
        brightness: 0.0,
        limiterKnee: 0.75,
        limiterStrength: 0.16
    )
}

enum EnhancerError: LocalizedError {
    case noVideoTrack
    case cannotCreateWriter
    case cannotCreateReader
    case cancelled
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "No video track found."
        case .cannotCreateWriter: return "Failed to initialize video writer."
        case .cannotCreateReader: return "Failed to read video file."
        case .cancelled: return "Process cancelled."
        case .exportFailed(let msg): return "Render failed: \(msg)"
        }
    }
}

final class VideoEnhancer: @unchecked Sendable {
    private let ciContext: CIContext
    private var isCancelled = false
    private let pauseCondition = NSCondition()
    private var isPausedForBackground = false
    private var isRenderingFrame = false
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var lifecycleObservers: [NSObjectProtocol] = []

    init() {
        let options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull()
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
    }

    func cancel() {
        pauseCondition.lock()
        isCancelled = true
        isPausedForBackground = false
        pauseCondition.broadcast()
        pauseCondition.unlock()
    }

    private func waitIfPaused() -> Bool {
        pauseCondition.lock()
        defer { pauseCondition.unlock() }
        while isPausedForBackground && !isCancelled { pauseCondition.wait() }
        return isCancelled
    }

    private func setPaused(_ paused: Bool) {
        pauseCondition.lock()
        isPausedForBackground = paused
        if !paused { pauseCondition.broadcast() }
        pauseCondition.unlock()
    }

    private func resumeFromBackground() -> Bool {
        pauseCondition.lock()
        let wasPaused = isPausedForBackground
        isPausedForBackground = false
        pauseCondition.broadcast()
        pauseCondition.unlock()
        return wasPaused
    }

    private func setRenderingFrame(_ active: Bool) {
        pauseCondition.lock()
        isRenderingFrame = active
        if !active { pauseCondition.broadcast() }
        pauseCondition.unlock()
    }

    private func waitForInFlightFrame(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        pauseCondition.lock()
        while isRenderingFrame && Date() < deadline { pauseCondition.wait(until: deadline) }
        pauseCondition.unlock()
    }

    @MainActor
    private func endBackgroundTaskIfNeeded() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    @MainActor
    private func startLifecycleMonitoring(onLog: @escaping @Sendable (String) -> Void) {
        stopLifecycleMonitoring()
        UIApplication.shared.isIdleTimerDisabled = true
        let nc = NotificationCenter.default
        let o1 = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.setPaused(true)
            MainActor.assumeIsolated {
                if self.bgTaskID == .invalid {
                    self.bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "Novedia4KRenderPause") {
                        Task { @MainActor [weak self] in self?.endBackgroundTaskIfNeeded() }
                    }
                }
            }
            onLog("> App backgrounded: render paused...")
        }
        let o2 = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.setPaused(true)
            self.waitForInFlightFrame(timeout: 1.5)
        }
        let o3 = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let wasPaused = self.resumeFromBackground()
            MainActor.assumeIsolated { self.endBackgroundTaskIfNeeded() }
            if wasPaused { onLog("> App resumed: continuing render...") }
        }
        lifecycleObservers = [o1, o2, o3]
    }

    @MainActor
    private func stopLifecycleMonitoring() {
        for obs in lifecycleObservers { NotificationCenter.default.removeObserver(obs) }
        lifecycleObservers.removeAll()
        endBackgroundTaskIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func makeHDRCIContext() -> CIContext {
        var options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingFormat: CIFormat.RGBAh
        ]
        if let cs = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) {
            options[.workingColorSpace] = cs
        }
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }

    private func detectDynamicRange(for videoTrack: AVAssetTrack) async -> VideoDynamicRange {
        guard let formatDescs = try? await videoTrack.load(.formatDescriptions) else {
            return .sdr
        }
        var detected: VideoDynamicRange = .sdr
        for desc in formatDescs {
            if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                let transfer = exts[kCVImageBufferTransferFunctionKey as String] as? String
                let primaries = exts[kCVImageBufferColorPrimariesKey as String] as? String
                if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
                    return .hdrHLG
                } else if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                    return .hdrPQ
                } else if primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
                    detected = .hdrHLG
                }
            }
        }
        return detected
    }

    private static func novediaMetadataItems() -> [AVMetadataItem] {
        let entries: [(AVMetadataIdentifier, String)] = [
            (.commonIdentifierSoftware, "Novedia"),
            (.commonIdentifierArtist, "Novedia"),
            (.commonIdentifierDescription, "Novedia Engine"),
            (.iTunesMetadataUserComment, "Novedia Engine")
        ]
        var items: [AVMetadataItem] = []
        for entry in entries {
            let item = AVMutableMetadataItem()
            item.identifier = entry.0
            item.value = entry.1 as NSString
            items.append(item)
        }
        return items
    }

    private static func clampDouble(_ value: Double, _ low: Double, _ high: Double) -> Double {
        return min(high, max(low, value))
    }

    private static func lerpDouble(_ a: Double, _ b: Double, _ t: Double) -> Double {
        return a + (b - a) * clampDouble(t, 0.0, 1.0)
    }

    private static func smoothstepFloat(_ x: Float) -> Float {
        let t = min(1.0, max(0.0, x))
        return t * t * (3.0 - 2.0 * t)
    }

    private static func histogramPercentile(_ hist: [Int], total: Int, fraction: Double) -> Double {
        guard total > 0 else { return 0.5 }
        let target = max(1, Int((Double(total) * clampDouble(fraction, 0.0, 1.0)).rounded()))
        var cumulative = 0
        for i in 0..<hist.count {
            cumulative += hist[i]
            if cumulative >= target {
                return Double(i) / 255.0
            }
        }
        return 1.0
    }

    private func analyzeVideoProfile(asset: AVURLAsset, durationSec: Double) async -> AdaptiveGradeProfile {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

        let fractions: [Double] = [0.15, 0.38, 0.62, 0.85]
        let sampleSize = 96
        let pixelCountPerFrame = sampleSize * sampleSize

        var lumaHist = [Int](repeating: 0, count: 256)
        var chromaHist = [Int](repeating: 0, count: 256)
        var totalPixels = 0
        var sumLuma = 0.0
        var shadowCount = 0
        var highlightCount = 0
        var highChromaCount = 0
        var hotRedCount = 0
        var edgeSum = 0.0
        var edgeCount = 0

        for frac in fractions {
            let sec = max(0.0, min(durationSec * frac, max(0.0, durationSec - 0.05)))
            let cmTime = CMTime(seconds: sec, preferredTimescale: 600)
            var sampledCG: CGImage?
            do {
                let generated = try await generator.image(at: cmTime)
                sampledCG = generated.image
            } catch {
                sampledCG = nil
            }
            guard let cgImg = sampledCG else { continue }

            autoreleasepool {
                var rgba = [UInt8](repeating: 0, count: pixelCountPerFrame * 4)
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
                let drew: Bool = rgba.withUnsafeMutableBytes { rawPtr -> Bool in
                    guard let baseAddr = rawPtr.baseAddress,
                          let ctx = CGContext(
                              data: baseAddr,
                              width: sampleSize,
                              height: sampleSize,
                              bitsPerComponent: 8,
                              bytesPerRow: sampleSize * 4,
                              space: colorSpace,
                              bitmapInfo: bitmapInfo
                          ) else {
                        return false
                    }
                    ctx.interpolationQuality = .low
                    ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
                    return true
                }
                guard drew else { return }

                var lumaGrid = [Double](repeating: 0.0, count: pixelCountPerFrame)
                for idx in 0..<pixelCountPerFrame {
                    let off = idx * 4
                    let r = Double(rgba[off]) / 255.0
                    let g = Double(rgba[off + 1]) / 255.0
                    let b = Double(rgba[off + 2]) / 255.0

                    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let mx = max(r, max(g, b))
                    let mn = min(r, min(g, b))
                    let chroma = mx - mn

                    lumaGrid[idx] = y
                    sumLuma += y
                    totalPixels += 1

                    let yBin = min(255, max(0, Int((y * 255.0).rounded())))
                    let cBin = min(255, max(0, Int((chroma * 255.0).rounded())))
                    lumaHist[yBin] += 1
                    chromaHist[cBin] += 1

                    if y < 0.08 { shadowCount += 1 }
                    if y > 0.90 { highlightCount += 1 }
                    if mx > 0.62 && chroma > 0.38 { highChromaCount += 1 }
                    if r > 0.58 && (r - max(g, b)) > 0.28 { hotRedCount += 1 }
                }

                for row in 0..<(sampleSize - 1) {
                    let rowOffset = row * sampleSize
                    for col in 0..<(sampleSize - 1) {
                        let i = rowOffset + col
                        let center = lumaGrid[i]
                        let dx = abs(lumaGrid[i + 1] - center)
                        let dy = abs(lumaGrid[i + sampleSize] - center)
                        edgeSum += (dx + dy) * 0.5
                        edgeCount += 1
                    }
                }
            }
        }

        guard totalPixels > 0 else {
            return .balancedDefault
        }

        let meanLuma = sumLuma / Double(totalPixels)
        let lumaP05 = Self.histogramPercentile(lumaHist, total: totalPixels, fraction: 0.05)
        let lumaP95 = Self.histogramPercentile(lumaHist, total: totalPixels, fraction: 0.95)
        let dynamicRange = max(0.0, lumaP95 - lumaP05)
        let chromaP95 = Self.histogramPercentile(chromaHist, total: totalPixels, fraction: 0.95)
        let shadowRatio = Double(shadowCount) / Double(totalPixels)
        let highlightRatio = Double(highlightCount) / Double(totalPixels)
        let highChromaRatio = Double(highChromaCount) / Double(totalPixels)
        let hotRedRatio = Double(hotRedCount) / Double(totalPixels)
        let edgeMean = edgeCount > 0 ? (edgeSum / Double(edgeCount)) : 0.05

        let isLowLight = (meanLuma < 0.16 && lumaP95 < 0.42 && shadowRatio > 0.40)

        let chromaFactor = Self.clampDouble((chromaP95 - 0.24) / 0.30, 0.0, 1.0)
        let hotFactor = Self.clampDouble(hotRedRatio * 3.5 + highChromaRatio * 2.2, 0.0, 1.0)
        let colorRisk = Self.clampDouble(chromaFactor * 0.55 + hotFactor * 0.45, 0.0, 1.0)

        var contrastNeed = Self.clampDouble((0.68 - dynamicRange) / 0.34, 0.0, 1.0)
        if colorRisk > 0.65 {
            contrastNeed *= 0.45
        }

        var vibrance = Self.lerpDouble(0.34, 0.10, colorRisk)
        var saturation = Self.lerpDouble(1.11, 1.01, colorRisk)
        var contrast = Self.lerpDouble(1.015, 1.045, contrastNeed)
        if colorRisk > 0.65 {
            contrast = min(contrast, 1.02)
        }
        if isLowLight {
            vibrance = min(vibrance, 0.16)
            saturation = min(saturation, 1.03)
            contrast = min(contrast, 1.02)
        }

        let sStrength = Self.lerpDouble(0.008, 0.022, contrastNeed) * (isLowLight ? 0.5 : 1.0)
        let lowScale = shadowRatio > 0.12 ? 0.50 : 1.0
        let highScale = highlightRatio > 0.10 ? 0.50 : 1.0
        let curveLow = 0.25 - (sStrength * lowScale)
        let curveHigh = 0.75 + (sStrength * highScale)

        let highlightAmount: Double
        if highlightRatio > 0.08 {
            highlightAmount = 0.80
        } else if colorRisk > 0.65 {
            highlightAmount = 0.88
        } else {
            highlightAmount = 0.84
        }

        let shadowAmount: Double
        if shadowRatio > 0.30 {
            shadowAmount = 0.15
        } else if shadowRatio > 0.12 {
            shadowAmount = 0.12
        } else {
            shadowAmount = 0.08
        }

        let clarityIntensity: Double
        let lumaSharpness: Double
        if isLowLight {
            clarityIntensity = 0.07
            lumaSharpness = 0.14
        } else {
            let sharpBias = Self.clampDouble((0.080 - edgeMean) / 0.050, 0.0, 1.0)
            clarityIntensity = Self.lerpDouble(0.13, 0.17, sharpBias)
            lumaSharpness = Self.lerpDouble(0.24, 0.32, sharpBias)
        }

        let limiterKnee = colorRisk > 0.65 ? 0.66 : 0.75
        var limiterStrength = Self.lerpDouble(0.10, 0.26, colorRisk)
        if hotRedRatio > 0.08 {
            limiterStrength = min(0.30, limiterStrength + 0.04)
        }
        if isLowLight {
            limiterStrength = max(limiterStrength, 0.14)
        }

        let profileName: String
        if isLowLight {
            profileName = "Low-Light Clean"
        } else if colorRisk >= 0.68 && hotRedRatio >= 0.06 {
            profileName = "Rich Color (Red-Safe)"
        } else if colorRisk >= 0.65 {
            profileName = "Rich Color Safe"
        } else if colorRisk <= 0.22 && chromaP95 < 0.30 && contrastNeed >= 0.40 {
            profileName = "Flat Boost"
        } else {
            profileName = "Balanced HD"
        }

        return AdaptiveGradeProfile(
            name: profileName,
            clarityIntensity: Float(clarityIntensity),
            lumaSharpness: Float(lumaSharpness),
            highlightAmount: Float(highlightAmount),
            shadowAmount: Float(shadowAmount),
            curveLow: curveLow,
            curveHigh: curveHigh,
            vibrance: Float(vibrance),
            saturation: Float(saturation),
            contrast: Float(contrast),
            brightness: 0.0,
            limiterKnee: Float(limiterKnee),
            limiterStrength: Float(limiterStrength)
        )
    }

    private static func makeChromaLimiterCubeData(
        dimension: Int,
        knee: Float,
        strength: Float
    ) -> Data {
        let size = max(2, dimension)
        let inv = 1.0 / Float(size - 1)
        let kneeSpan = max(0.05, 1.0 - knee)
        var cube = [Float](repeating: 0.0, count: size * size * size * 4)
        var offset = 0

        for bi in 0..<size {
            let b = Float(bi) * inv
            for gi in 0..<size {
                let g = Float(gi) * inv
                for ri in 0..<size {
                    let r = Float(ri) * inv

                    let peak = max(r, max(g, b))
                    let valley = min(r, min(g, b))
                    let chroma = peak - valley

                    var outR = r
                    var outG = g
                    var outB = b

                    if peak > knee && chroma > 0.38 {
                        let tPeak = smoothstepFloat((peak - knee) / kneeSpan)
                        let tChroma = smoothstepFloat((chroma - 0.38) / 0.45)
                        let warmBias: Float = (r > g && r > b) ? 1.18 : 1.0
                        let pull = min(0.36, tPeak * tChroma * strength * warmBias)
                        if pull > 0.0001 {
                            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            let keep = 1.0 - pull
                            outR = min(1.0, max(0.0, luma + (r - luma) * keep))
                            outG = min(1.0, max(0.0, luma + (g - luma) * keep))
                            outB = min(1.0, max(0.0, luma + (b - luma) * keep))
                        }
                    }

                    cube[offset] = outR
                    cube[offset + 1] = outG
                    cube[offset + 2] = outB
                    cube[offset + 3] = 1.0
                    offset += 4
                }
            }
        }

        return cube.withUnsafeBufferPointer { ptr -> Data in
            return Data(buffer: ptr)
        }
    }

    func inspectVideo(url: URL) async throws -> VideoMetadata {
        let asset = AVURLAsset(url: url)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw EnhancerError.noVideoTrack
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let transformed = naturalSize.applying(transform)
        let w = Int(abs(transformed.width))
        let h = Int(abs(transformed.height))
        let duration = try await asset.load(.duration)
        let durSec = max(CMTimeGetSeconds(duration), 0.1)
        let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let dynamicRange = await detectDynamicRange(for: videoTrack)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = (attrs?[.size] as? NSNumber)?.doubleValue ?? 0
        return VideoMetadata(
            fileName: url.lastPathComponent,
            fileSizeMB: bytes / (1_000_000.0),
            width: w,
            height: h,
            durationSec: durSec,
            fps: nominalFPS > 0 ? nominalFPS : 30.0,
            dynamicRange: dynamicRange
        )
    }

    private func cgOrientation(from transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let angle = Int((atan2(transform.b, transform.a) * 180.0 / .pi).rounded())
        let norm = ((angle % 360) + 360) % 360
        let det = transform.a * transform.d - transform.b * transform.c
        let isMirrored = det < 0

        switch (norm, isMirrored) {
        case (90, false): return .right
        case (90, true): return .rightMirrored
        case (180, false): return .down
        case (180, true): return .downMirrored
        case (270, false): return .left
        case (270, true): return .leftMirrored
        case (_, true): return .upMirrored
        default: return .up
        }
    }

    private func makeWatermarkImage(resolutionScale: CGFloat = 1.0, isHDR: Bool = false) -> CIImage? {
        let fontSize: CGFloat = (10.0 * max(1.0, resolutionScale)).rounded()
        let font = CTFontCreateWithName("HelveticaNeue" as CFString, fontSize, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35)
        ]
        let attrStr = NSAttributedString(string: "novedia", attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let textHeight = ascent + descent

        let pad: CGFloat = 2.0
        let width = max(2, Int((textWidth + pad * 2).rounded(.up)))
        let height = max(2, Int((textHeight + pad * 2).rounded(.up)))

        let colorSpace = (isHDR ? CGColorSpace(name: CGColorSpace.sRGB) : nil) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldSmoothFonts(true)

        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: pad, y: pad + descent)
        CTLineDraw(line, ctx)

        guard let cgImg = ctx.makeImage() else { return nil }
        if isHDR {
            return CIImage(cgImage: cgImg)
        }
        return CIImage(cgImage: cgImg, options: [.colorSpace: NSNull()])
    }

    private func alignToTarget(_ image: CIImage, width: Int, height: Int) -> CIImage {
        let targetBounds = CGRect(x: 0, y: 0, width: width, height: height)
        var aligned = image
        if aligned.extent.origin.x != 0 || aligned.extent.origin.y != 0 {
            aligned = aligned.transformed(by: CGAffineTransform(
                translationX: -aligned.extent.origin.x,
                y: -aligned.extent.origin.y
            ))
        }
        let w = aligned.extent.width
        let h = aligned.extent.height
        if w > 0 && h > 0 && (abs(w - CGFloat(width)) > 0.5 || abs(h - CGFloat(height)) > 0.5) {
            let sx = CGFloat(width) / w
            let sy = CGFloat(height) / h
            aligned = aligned.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        return aligned.cropped(to: targetBounds)
    }

    private func applyAdaptiveHDGrade(
        to image: CIImage,
        profile: AdaptiveGradeProfile,
        limiterCubeData: Data?,
        limiterCubeDim: Int
    ) -> CIImage {
        var graded = image

        let hlShadow = CIFilter.highlightShadowAdjust()
        hlShadow.inputImage = graded
        hlShadow.highlightAmount = profile.highlightAmount
        hlShadow.shadowAmount = profile.shadowAmount
        if let out = hlShadow.outputImage { graded = out }

        let curve = CIFilter.toneCurve()
        curve.inputImage = graded
        curve.point0 = CGPoint(x: 0.0, y: 0.0)
        curve.point1 = CGPoint(x: 0.25, y: profile.curveLow)
        curve.point2 = CGPoint(x: 0.50, y: 0.50)
        curve.point3 = CGPoint(x: 0.75, y: profile.curveHigh)
        curve.point4 = CGPoint(x: 1.0, y: 1.0)
        if let out = curve.outputImage { graded = out }

        let vibrance = CIFilter.vibrance()
        vibrance.inputImage = graded
        vibrance.amount = profile.vibrance
        if let out = vibrance.outputImage { graded = out }

        let colorCtrl = CIFilter.colorControls()
        colorCtrl.inputImage = graded
        colorCtrl.saturation = profile.saturation
        colorCtrl.contrast = profile.contrast
        colorCtrl.brightness = profile.brightness
        if let out = colorCtrl.outputImage { graded = out }

        if let cubeData = limiterCubeData {
            let limiter = CIFilter.colorCube()
            limiter.inputImage = graded
            limiter.cubeDimension = Float(limiterCubeDim)
            limiter.cubeData = cubeData
            if let out = limiter.outputImage { graded = out }
        }

        return graded
    }

    private func applyDiagonalWatermark(
        to image: CIImage,
        watermark: CIImage,
        timeSec: Double,
        durationSec: Double,
        targetWidth: Int,
        targetHeight: Int
    ) -> CIImage {
        let tw = CGFloat(targetWidth)
        let th = CGFloat(targetHeight)
        let wmW = watermark.extent.width
        let wmH = watermark.extent.height

        let wmScale = max(1.0, CGFloat(min(targetWidth, targetHeight)) / 1080.0)
        let margin: CGFloat = (10.0 * wmScale).rounded()

        let startX = margin
        let endX = max(startX, tw - margin - wmW)
        let endY = margin
        let startY = max(endY, th - margin - wmH)

        let safeTime = timeSec.isFinite ? max(0.0, timeSec) : 0.0
        let progress = CGFloat(min(1.0, safeTime / max(durationSec, 0.001)))

        let px = (startX + (endX - startX) * progress).rounded()
        let py = (startY + (endY - startY) * progress).rounded()

        let moved = watermark.transformed(by: CGAffineTransform(translationX: px, y: py))
        return moved.composited(over: image)
    }

    func enhance(
        inputURL: URL,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double, Int, Int) -> Void,
        onLog: @escaping @Sendable (String) -> Void
    ) async throws {
        pauseCondition.lock()
        isCancelled = false
        isPausedForBackground = false
        isRenderingFrame = false
        pauseCondition.unlock()
        try? FileManager.default.removeItem(at: outputURL)
        await startLifecycleMonitoring(onLog: onLog)
        defer { Task { @MainActor in self.stopLifecycleMonitoring() } }

        let asset = AVURLAsset(url: inputURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw EnhancerError.noVideoTrack
        }

        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let orientation = cgOrientation(from: preferredTransform)

        let transformedSize = naturalSize.applying(preferredTransform)
        let displayWidth = max(2.0, abs(transformedSize.width))
        let displayHeight = max(2.0, abs(transformedSize.height))

        let duration = try await asset.load(.duration)
        let durationSec = max(CMTimeGetSeconds(duration), 0.1)
        let nominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let estTotalFrames = max(1, Int((durationSec * (nominalFPS > 0 ? nominalFPS : 30.0)).rounded()))

        let shortSide = min(displayWidth, displayHeight)
        let maxShortSide: CGFloat = 2160.0
        let scaleFactor: CGFloat = (shortSide > maxShortSide && shortSide > 0) ? (maxShortSide / shortSide) : 1.0
        let targetWidth = max(2, Int((displayWidth * scaleFactor).rounded()) / 2 * 2)
        let targetHeight = max(2, Int((displayHeight * scaleFactor).rounded()) / 2 * 2)
        let targetShortSide = min(targetWidth, targetHeight)
        let resScale = max(1.0, Float(targetShortSide) / 1080.0)
        let needsScale = (scaleFactor < 0.9999)

        let dynamicRange = await detectDynamicRange(for: videoTrack)
        let isHDR = dynamicRange.isHDR

        let ceilingBps = (targetShortSide > 1080) ? 28_000_000 : 24_000_000
        let maxBudgetBps = Int((95.0 * 8.0 * 1024.0 * 1024.0) / durationSec)
        let targetBitrate = min(ceilingBps, max(4_000_000, maxBudgetBps))
        let effectiveFPS = min(60.0, max(24.0, nominalFPS > 0 ? nominalFPS : 30.0))
        let gopSeconds: Double = 1.0
        let gopKeyFrameInterval = max(12, Int((effectiveFPS * gopSeconds).rounded()))
        let watermarkCI = makeWatermarkImage(resolutionScale: CGFloat(resScale), isHDR: isHDR)

        let gradeProfile = await analyzeVideoProfile(asset: asset, durationSec: durationSec)
        let limiterCubeDim = 33
        let limiterCubeData: Data? = isHDR ? nil : Self.makeChromaLimiterCubeData(
            dimension: limiterCubeDim,
            knee: gradeProfile.limiterKnee,
            strength: gradeProfile.limiterStrength
        )

        let scaleTag = needsScale ? "4K Cap" : "1:1"
        onLog("> Target: \(targetWidth)×\(targetHeight) (\(scaleTag) • \(dynamicRange.logLabel)) • HEVC \(targetBitrate / 1_000_000) Mbps • GOP 1s")
        onLog("> Engine: Metal GPU [OK]")
        onLog(gradeProfile.terminalLogLine)
        onLog("> Audio: \(audioTrack != nil ? "AAC 192kbps Stereo [SYNC]" : "No Audio")")
        onLog("> Starting render (\(estTotalFrames) frames)...")

        guard let reader = try? AVAssetReader(asset: asset) else {
            throw EnhancerError.cannotCreateReader
        }
        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mp4) else {
            throw EnhancerError.cannotCreateWriter
        }
        writer.metadata = Self.novediaMetadataItems()

        let readerPixelFormat: OSType = isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_32BGRA
        let writerPixelFormat: OSType = isHDR
            ? kCVPixelFormatType_64RGBAHalf
            : kCVPixelFormatType_32BGRA

        let readerVideoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat]
        )
        readerVideoOutput.alwaysCopiesSampleData = false
        reader.add(readerVideoOutput)

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoMaxKeyFrameIntervalKey: gopKeyFrameInterval,
            AVVideoMaxKeyFrameIntervalDurationKey: gopSeconds,
            AVVideoExpectedSourceFrameRateKey: max(1, Int(effectiveFPS.rounded())),
            AVVideoProfileLevelKey: isHDR
                ? (kVTProfileLevel_HEVC_Main10_AutoLevel as String)
                : (kVTProfileLevel_HEVC_Main_AutoLevel as String)
        ]

        let colorProps: [String: Any]
        switch dynamicRange {
        case .sdr:
            colorProps = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        case .hdrHLG:
            colorProps = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        case .hdrPQ:
            colorProps = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }

        let writerVideoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: targetWidth,
            AVVideoHeightKey: targetHeight,
            AVVideoColorPropertiesKey: colorProps,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let writerVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: writerVideoSettings)
        writerVideoInput.transform = .identity
        writerVideoInput.expectsMediaDataInRealTime = false
        writerVideoInput.preferredMediaChunkDuration = CMTime(value: 1, timescale: 5)

        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: writerPixelFormat,
            kCVPixelBufferWidthKey as String: targetWidth,
            kCVPixelBufferHeightKey as String: targetHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerVideoInput,
            sourcePixelBufferAttributes: pixelBufferAttrs
        )
        writer.add(writerVideoInput)

        var readerAudioOutput: AVAssetReaderTrackOutput?
        var writerAudioInput: AVAssetWriterInput?
        if let aTrack = audioTrack {
            let audioReadSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let rAudio = AVAssetReaderTrackOutput(track: aTrack, outputSettings: audioReadSettings)
            rAudio.alwaysCopiesSampleData = false
            if reader.canAdd(rAudio) {
                reader.add(rAudio)
                readerAudioOutput = rAudio
            }

            let audioWriteSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44100,
                AVEncoderBitRateKey: 192_000
            ]
            let wAudio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioWriteSettings)
            wAudio.expectsMediaDataInRealTime = false
            wAudio.preferredMediaChunkDuration = CMTime(value: 1, timescale: 5)
            if writer.canAdd(wAudio) {
                writer.add(wAudio)
                writerAudioInput = wAudio
            }
        }

        writer.shouldOptimizeForNetworkUse = true
        guard reader.startReading(), writer.startWriting() else {
            throw EnhancerError.exportFailed(reader.error?.localizedDescription ?? writer.error?.localizedDescription ?? "Unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let ciContext = isHDR ? makeHDRCIContext() : self.ciContext
        let hdrOutColorSpace: CGColorSpace?
        switch dynamicRange {
        case .sdr:
            hdrOutColorSpace = nil
        case .hdrHLG:
            hdrOutColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        case .hdrPQ:
            hdrOutColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        }
        let clarityRadius: Float = 14.0 * resScale
        let lumaSharpRadius: Float = 0.90 * (1.0 + (resScale - 1.0) * 0.5)
        let effectiveClarityIntensity: Float = isHDR ? (gradeProfile.clarityIntensity * 0.65) : gradeProfile.clarityIntensity
        let effectiveLumaSharpness: Float = isHDR ? (gradeProfile.lumaSharpness * 0.75) : gradeProfile.lumaSharpness

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            let videoQueue = DispatchQueue(label: "com.novmiui.novedia4k.video", qos: .userInitiated)
            let audioQueue = DispatchQueue(label: "com.novmiui.novedia4k.audio", qos: .userInitiated)

            var videoFinished = false
            var frameCount = 0
            group.enter()
            writerVideoInput.requestMediaDataWhenReady(on: videoQueue) {
                while writerVideoInput.isReadyForMoreMediaData && !videoFinished {
                    if self.waitIfPaused() {
                        videoFinished = true
                        writerVideoInput.markAsFinished()
                        reader.cancelReading()
                        group.leave()
                        return
                    }

                    self.setRenderingFrame(true)
                    guard let sampleBuffer = readerVideoOutput.copyNextSampleBuffer() else {
                        self.setRenderingFrame(false)
                        videoFinished = true
                        writerVideoInput.markAsFinished()
                        group.leave()
                        return
                    }

                    frameCount += 1
                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let ptsSec = CMTimeGetSeconds(pts)

                    autoreleasepool {
                        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                              let pool = adaptor.pixelBufferPool else { return }

                        var ciImage: CIImage
                        if isHDR {
                            ciImage = CIImage(cvPixelBuffer: imageBuffer)
                        } else {
                            ciImage = CIImage(cvPixelBuffer: imageBuffer, options: [.colorSpace: NSNull()])
                        }
                        if orientation != .up {
                            ciImage = ciImage.oriented(orientation)
                            if ciImage.extent.origin != .zero {
                                ciImage = ciImage.transformed(by: CGAffineTransform(
                                    translationX: -ciImage.extent.origin.x,
                                    y: -ciImage.extent.origin.y
                                ))
                            }
                        }

                        if needsScale {
                            let lanczos = CIFilter.lanczosScaleTransform()
                            lanczos.inputImage = ciImage
                            lanczos.scale = Float(scaleFactor)
                            lanczos.aspectRatio = 1.0
                            if let out = lanczos.outputImage { ciImage = out }
                        }

                        let srcExtent = ciImage.extent

                        let clarity = CIFilter.unsharpMask()
                        clarity.inputImage = ciImage.clampedToExtent()
                        clarity.radius = clarityRadius
                        clarity.intensity = effectiveClarityIntensity
                        if let out = clarity.outputImage?.cropped(to: srcExtent) {
                            ciImage = out
                        }

                        let lumaSharp = CIFilter.sharpenLuminance()
                        lumaSharp.inputImage = ciImage.clampedToExtent()
                        lumaSharp.radius = lumaSharpRadius
                        lumaSharp.sharpness = effectiveLumaSharpness
                        if let out = lumaSharp.outputImage?.cropped(to: srcExtent) {
                            ciImage = out
                        }

                        if isHDR {
                            let hdrVib = CIFilter.vibrance()
                            hdrVib.inputImage = ciImage
                            hdrVib.amount = min(gradeProfile.vibrance * 0.45, 0.10)
                            if let out = hdrVib.outputImage {
                                ciImage = out
                            }
                        } else {
                            ciImage = self.applyAdaptiveHDGrade(
                                to: ciImage,
                                profile: gradeProfile,
                                limiterCubeData: limiterCubeData,
                                limiterCubeDim: limiterCubeDim
                            )
                        }

                        if let watermarkCI {
                            ciImage = self.applyDiagonalWatermark(
                                to: ciImage,
                                watermark: watermarkCI,
                                timeSec: ptsSec,
                                durationSec: durationSec,
                                targetWidth: targetWidth,
                                targetHeight: targetHeight
                            )
                        }

                        var outPixelBuffer: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPixelBuffer)
                        if let outBuf = outPixelBuffer {
                            let bounds = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
                            if isHDR {
                                CVBufferSetAttachment(outBuf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                                let tfKey: CFString = (dynamicRange == .hdrPQ)
                                    ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
                                    : kCVImageBufferTransferFunction_ITU_R_2100_HLG
                                CVBufferSetAttachment(outBuf, kCVImageBufferTransferFunctionKey, tfKey, .shouldPropagate)
                                CVBufferSetAttachment(outBuf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
                            }
                            ciContext.render(ciImage.cropped(to: bounds), to: outBuf, bounds: bounds, colorSpace: hdrOutColorSpace)
                            adaptor.append(outBuf, withPresentationTime: pts)
                        }
                    }

                    self.setRenderingFrame(false)
                    let progress = min(0.95, max(0.0, ptsSec / durationSec))
                    onProgress(progress, frameCount, estTotalFrames)
                }
            }

            if let rAudio = readerAudioOutput, let wAudio = writerAudioInput {
                var audioFinished = false
                group.enter()
                wAudio.requestMediaDataWhenReady(on: audioQueue) {
                    while wAudio.isReadyForMoreMediaData && !audioFinished {
                        if self.waitIfPaused() {
                            audioFinished = true
                            wAudio.markAsFinished()
                            group.leave()
                            return
                        }

                        guard let audioSample = rAudio.copyNextSampleBuffer() else {
                            audioFinished = true
                            wAudio.markAsFinished()
                            group.leave()
                            return
                        }

                        wAudio.append(audioSample)
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                if self.isCancelled {
                    writer.cancelWriting()
                    continuation.resume(throwing: EnhancerError.cancelled)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }

        await writer.finishWriting()
        if writer.status == .failed {
            let rawErr = writer.error?.localizedDescription ?? "Video writer failed."
            if rawErr.localizedCaseInsensitiveContains("interrupted") {
                throw EnhancerError.exportFailed("Render interrupted by iOS after staying in the background too long. Keep Novedia open while processing.")
            }
            throw EnhancerError.exportFailed(rawErr)
        }

        let outAttrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
        let outMB = ((outAttrs?[.size] as? NSNumber)?.doubleValue ?? 0) / 1_000_000.0
        onLog(String(format: "> Output: %.1f MB • HEVC (%@) Complete [OK]", outMB, dynamicRange.logLabel))
        onProgress(1.0, estTotalFrames, estTotalFrames)
    }
}
