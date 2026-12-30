import SwiftUI

struct ScheduleView: View {
    @ObservedObject var zernio: ZernioStore

    private let cardFill = Color(red: 0.07, green: 0.08, blue: 0.10)
    private let listCardFill = Color(red: 0.05, green: 0.06, blue: 0.08)
    private let cardStroke = Color.white.opacity(0.18)
    private let dividerColor = Color.white.opacity(0.10)
    private let mintGreen = Color(red: 0.28, green: 0.85, blue: 0.56)
    private let activeBadgeBg = Color(red: 0.10, green: 0.24, blue: 0.17)
    private let amberText = Color(red: 0.98, green: 0.78, blue: 0.24)
    private let amberBg = Color(red: 0.24, green: 0.19, blue: 0.08)
    private let amberDot = Color(red: 0.96, green: 0.72, blue: 0.14)

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                accountHeaderCard
                scheduledListCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: zernio.apiKey) {
                await zernio.refreshSchedule()
            }
        }
    }

    private var accountHeaderCard: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(accountTitle)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(accountSubtitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(accountSubtitleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(isAccountActive ? "ACTIVE" : "OFFLINE")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(isAccountActive ? mintGreen : Color.white.opacity(0.55))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(isAccountActive ? activeBadgeBg : Color.white.opacity(0.10))
                .clipShape(Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(cardFill)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(cardStroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private var scheduledListCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("SCHEDULED (\(zernio.scheduledPosts.count))")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .tracking(1.4)
                    .foregroundStyle(Color.white.opacity(0.65))

                Spacer()

                if zernio.isLoadingSchedule {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(amberDot)
                } else {
                    Circle()
                        .fill(amberDot)
                        .frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            ScrollView {
                if !zernio.hasAPIKey {
                    emptyStateMessage("Add your Zernio API key in Settings.")
                } else if zernio.isLoadingSchedule && zernio.scheduledPosts.isEmpty {
                    emptyStateMessage("Syncing schedule from Zernio...")
                } else if let err = zernio.scheduleError, zernio.scheduledPosts.isEmpty {
                    emptyStateMessage(err, isError: true)
                } else if zernio.scheduledPosts.isEmpty {
                    emptyStateMessage("No scheduled posts yet.")
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(zernio.scheduledPosts.enumerated()), id: \.element.id) { idx, post in
                            scheduleRow(post)
                            if idx < zernio.scheduledPosts.count - 1 {
                                Rectangle()
                                    .fill(dividerColor)
                                    .frame(height: 1)
                            }
                        }
                    }
                }
            }
            .refreshable {
                await zernio.refreshSchedule()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(listCardFill)
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(cardStroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }

    private func scheduleRow(_ post: ZernioScheduledPost) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(formatScheduleBadge(post.scheduledFor))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .tracking(0.5)
                    .foregroundStyle(amberText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(amberBg)
                    .clipShape(Capsule())

                Spacer(minLength: 8)

                Text(localTimeZoneCode(for: post.scheduledFor))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
            }

            Text(post.caption)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.white)
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 18)
    }

    private func emptyStateMessage(_ text: String, isError: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(isError ? Color.orange.opacity(0.90) : Color.white.opacity(0.45))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .padding(.top, 48)
            .frame(maxWidth: .infinity)
    }

    private var isAccountActive: Bool {
        zernio.hasAPIKey && zernio.selectedAccount != nil
    }

    private var accountTitle: String {
        if let acc = zernio.selectedAccount {
            return acc.handleLabel
        }
        return zernio.hasAPIKey ? "Zernio Account" : "Not Connected"
    }

    private var accountSubtitle: String {
        if !zernio.hasAPIKey {
            return "Set API key in Settings"
        }
        if zernio.isLoadingSchedule {
            return "Syncing from Zernio..."
        }
        if zernio.selectedAccount != nil {
            return "Synced from Zernio"
        }
        return "No TikTok account found"
    }

    private var accountSubtitleColor: Color {
        if isAccountActive {
            return mintGreen
        }
        return Color.white.opacity(0.55)
    }

    private func formatScheduleBadge(_ date: Date) -> String {
        let cal = Calendar.current
        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.timeZone = TimeZone.current
        timeFmt.dateFormat = "HH:mm"
        let timeStr = timeFmt.string(from: date)

        if cal.isDateInToday(date) {
            return "TODAY • \(timeStr)"
        }
        if cal.isDateInTomorrow(date) {
            return "TOMORROW • \(timeStr)"
        }

        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.timeZone = TimeZone.current
        dayFmt.dateFormat = "MMM d"
        let dayStr = dayFmt.string(from: date).uppercased()
        return "\(dayStr) • \(timeStr)"
    }

    private func localTimeZoneCode(for date: Date) -> String {
        let tz = TimeZone.current
        switch tz.identifier {
        case "Asia/Jakarta", "Asia/Pontianak":
            return "WIB"
        case "Asia/Makassar":
            return "WITA"
        case "Asia/Jayapura":
            return "WIT"
        default:
            return tz.abbreviation(for: date) ?? "LOCAL"
        }
    }
}
