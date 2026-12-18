# Pak Download Manager

A fast, lightweight, privacy-first, cross-platform download manager built with **Rust** (`pak-core`) and **Flutter**.

---

## Key Features

- **Multi-Segment Acceleration Engine (`pak-core`):** Async `tokio` HTTP/1.1 multi-connection engine with dynamic segment splitting, `If-Range` resume safety, sparse `.pak.part` pre-allocation, and token-bucket speed limiting.
- **BitTorrent & Magnet Support:** Built-in `librqbit` engine supporting `magnet:?` links and `.torrent` files.
- **Social, Video & Playlist Downloader:** Supports YouTube (videos & full playlists with resolution/size preview), TikTok (no watermark), Instagram, and Facebook.
- **Built-in Media Converter:** Batch single-file or complete-folder conversion to MP3, M4A, WAV, FLAC, MP4, MKV, WEBM, and GIF via FFmpeg.
- **Remote ZIP Preview:** Inspect and extract individual files from remote `.zip` archives over HTTP `Range` requests without downloading the full archive.
- **Offline Wi-Fi Handoff (PC ↔ Phone):** Send download links directly between your Android phone and Windows PC over local Wi-Fi using a 6-digit pairing PIN.
- **Privacy & Security:** `#![deny(unsafe_code)]` in `pak-core`, URL/filename path-traversal sanitization, SHA-256 verification, DNS-over-HTTPS (DoH), and a PIN-locked Privacy Vault.
- **Browser Companion Extension:** Manifest V3 extension for Chrome, Edge, and Brave with download interception, video overlay pill, and page file scanner.
- **OTA Auto-Updater:** OS- and Android-ABI-aware updater via Cloudflare Worker proxy with zero hardcoded tokens.

---

## Architecture

```text
Pak Download Manager/
├── lib/                     # Cross-platform Flutter UI & controllers
├── rust/
│   ├── pak-core/            # Pure safe Rust engine (HTTP/1.1, Torrent, Remote ZIP, DoH)
│   ├── pak-ffi/             # Thin C-ABI FFI bridge (pak_ffi.dll / libpak_ffi.so)
│   └── pak-nmhost/          # Browser Native Messaging host (pak-nmhost.exe)
├── extension/               # Manifest V3 Chrome/Edge/Brave extension
├── packaging/windows/       # Inno Setup (.exe) installer & Native Messaging manifest
└── .github/workflows/       # Multi-OS release CI/CD pipeline
```

---

## Building from Source

```powershell
# 1. Build Rust native libraries
cd rust
cargo test --workspace
cargo build --release -p pak-ffi -p pak-nmhost
cd ..

# 2. Verify & run Flutter
flutter pub get
flutter analyze
flutter test
flutter run -d windows
```

---

## Developer

- **Name:** Muhammad Adrees
- **Email:** [adrees.saleem20222@gmail.com](mailto:adrees.saleem20222@gmail.com)
- **Portfolio:** https://madreesdigipro.blogspot.com/
- **Support:** https://madreesdigipro.blogspot.com/p/support.html
- **Donate:** https://madreesdigipro.blogspot.com/p/donate.html
- **Terms of Services:** https://madreesdigipro.blogspot.com/p/terms-of-service.html
- **Privacy Policy:** https://madreesdigipro.blogspot.com/p/privacy-policy.html
