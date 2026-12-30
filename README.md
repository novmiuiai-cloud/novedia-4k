# NOVEDIA 4K v4.5

Native iOS 4K video enhancer with **1:1 Resolution Pass-Through (up to 4K 2160×3840 without upscaling)**, **Adaptive Metal GPU Color Grading**, **Anti-Compression Method (OQM Silent-Tail, MIT)**, **100% Local Apple Vision Auto-Caption**, and **Direct TikTok Upload & Live Schedule via Zernio API (BYOK Keychain)**.

## Recommended Specs & Limits
- **Resolution:** Native **1:1 Pass-Through** up to **4K (`2160×3840` vertical / `3840×2160` horizontal)** — videos below 4K are kept at their original resolution without upscaling; inputs above 4K are capped at `2160p`.
- **Frame Rate:** Up to `60 fps`
- **File Size Limit:** `< 100 MB` (auto-budgeted `< 95 MB`)
- **Max Bitrate Ceiling:** Up to `28 Mbps`

## Output Video Codec (`Fix Lag Novedia Engine`)
- **HEVC 4K Max (Default):** Up to `28 Mbps` (4K) / `24 Mbps` (≤1080p), `1s GOP`.
- **H.264 Anti-Lag (Checked):** Up to `26 Mbps` (4K) / `18 Mbps` (≤1080p), `0.5s GOP`.
