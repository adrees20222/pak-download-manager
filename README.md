<div align="center">

# ⚡ Pak Download Manager (PakDM)

### Ultra-Fast, Lightweight, Privacy-First Cross-Platform Download Manager & All-in-One Social Video Downloader

**Windows • Android • macOS • Linux • Chrome / Edge / Brave Extension**

[![Latest Release](https://img.shields.io/github/v/release/adrees20222/pak-download-manager?style=for-the-badge&color=0E7C5B&label=Latest%20Release)](https://github.com/adrees20222/pak-download-manager/releases/latest)
[![Total Downloads](https://img.shields.io/github/downloads/adrees20222/pak-download-manager/total?style=for-the-badge&color=1D6F42&label=Downloads)](https://github.com/adrees20222/pak-download-manager/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-0E7C5B?style=for-the-badge)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-Windows%20%7C%20Android%20%7C%20macOS%20%7C%20Linux-0E7C5B?style=for-the-badge)](#download-installers)
[![Offline First](https://img.shields.io/badge/100%25%20Offline-Zero%20Ads%20%7C%20Zero%20Tracking-2E7D32?style=for-the-badge)](#privacy--security)

**One open-source, lightweight app to replace IDM, VidMate, SnapTube, TikTok/Instagram/YouTube downloaders, Media Converters, and Torrent clients — 100% Free, Ad-Free, Offline-First.**

[⬇️ Download Latest Release (v1.4.2)](https://github.com/adrees20222/pak-download-manager/releases/latest) • [🌐 Website](https://adrees20222.github.io/pak-download-manager/) • [🎬 Watch Demo Video](#-demo--walkthrough-video) • [🧩 Browser Extension Guide](#-browser-extension-setup-chrome--edge--brave) • [🤝 Support](https://madreesdigipro.blogspot.com/p/support.html) • [☕ Donate](https://madreesdigipro.blogspot.com/p/donate.html)

</div>

---

## 🎬 Demo & Walkthrough Video

Watch the complete **3-minute animated feature walkthrough & setup guide** (with English voiceover & subtitles):

<div align="center">

<video src="https://github.com/adrees20222/pak-download-manager/releases/download/v1.4.2/PakDM-Promo-16x9-1080p.mp4" controls width="100%"></video>

▶️ **[Watch / Download 16:9 HD Demo (1080p)](https://github.com/adrees20222/pak-download-manager/releases/download/v1.4.2/PakDM-Promo-16x9-1080p.mp4)** &nbsp;|&nbsp; 📱 **[Watch / Download 9:16 Vertical (Reels / Shorts / TikTok)](https://github.com/adrees20222/pak-download-manager/releases/download/v1.4.2/PakDM-Promo-9x16-Vertical.mp4)**

</div>

---

## 🚀 Overview

**Pak Download Manager (PakDM)** is a modern, open-source, high-speed download accelerator and all-in-one social media downloader built with a **native Rust multi-segment engine** (`pak-core` / `pak-ffi`) and **Flutter UI**. Designed to be ultra-lightweight, completely ad-free, and fully offline (no third-party servers, no accounts, no tracking), PakDM works seamlessly across **Windows, Android, macOS, and Linux**.

Whether you want to accelerate large files with up to **32 parallel connections**, grab **watermark-free TikTok videos**, save **YouTube videos, Shorts, playlists & MP3/M4A audio**, download **Instagram Reels, Facebook & X/Twitter videos**, inspect **Remote ZIPs**, or download **BitTorrent / Magnet links** — PakDM handles everything in one clean interface.

---

## ⬇️ Download Installers

Choose the installer for your device from the **[Latest Release (v1.4.2)](https://github.com/adrees20222/pak-download-manager/releases/latest)**:

| Platform | File | Best For |
| :--- | :--- | :--- |
| **🪟 Windows (64-bit)** | `PakDownloadManager-Setup-v1.4.2.exe` | Full Windows installer (includes Rust engine, Native Host, System Tray & Browser Extension) |
| **🤖 Android (Recommended)** | `pakdm-android-arm64-v8a-v1.4.2.apk` | Most modern 64-bit Android phones (smallest download ~21 MB) |
| **🤖 Android (Universal)** | `pakdm-android-universal-v1.4.2.apk` | All-in-one APK compatible with every Android CPU architecture |
| **🤖 Android (32-bit)** | `pakdm-android-armeabi-v7a-v1.4.2.apk` | Older 32-bit Android smartphones |
| **🤖 Android (x86_64)** | `pakdm-android-x86_64-v1.4.2.apk` | Android tablets, Chromebooks & emulators |
| **🍎 macOS** | `pakdm-macos-universal.dmg` | Apple Silicon & Intel Macs |
| **🐧 Linux (64-bit)** | `pakdm-linux-x64.tar.gz` | Ubuntu, Debian, Fedora, Arch & other Linux distributions |
| **🧩 Browser Extension** | `pakdm-extension-v1.4.2.zip` | Chrome, Microsoft Edge & Brave Companion Extension (also bundled inside Windows Setup) |

> **Automatic Updates (OTA):** Both Windows and Android versions include built-in one-click OTA updates that automatically detect your OS and CPU architecture.

---

## ✨ Key Features

### ⚡ High-Speed Multi-Segment Download Engine
- **Up to 32 Parallel Connections (Desktop Rust Engine)** and **4-Connection Parallel Range / HLS Acceleration (Android)** with live per-segment progress bars.
- **Pause, Resume & Auto-Retry** with crash-safe persistence and automatic duplicate renaming (`video (1).mp4`, `video (2).mp4`) — never overwrites your existing files.
- **Organized Default Folder:** Automatically saves downloads cleanly into **`Downloads/PakDM`** on both Windows and Android (customizable anytime in Settings) and refreshes Android Gallery automatically.
- **Background Downloads & Live Notifications:** Keeps downloading smoothly in the background on Android (with live progress, completion, and error notifications) and stays minimized in the Windows System Tray without interrupting your browsing.

### 🎬 All-in-One Social Video, Shorts, Reels & Playlist Downloader
- **YouTube Videos, Shorts & Full Playlists:** Fast resolution & file-size preview (`1080p`, `720p`, `480p`, `360p`), VLC-style codec tags (`H.264`, `VP9`, `AV1`, `AAC`), direct **MP3 / M4A Audio-Only** extraction, and automatic **VISIONOS HLS + Range fallback** for 0% HTTP 403 errors and 100% crisp audio.
- **TikTok Watermark-Free Downloader:** Instant HD no-watermark MP4 and MP3 audio extraction.
- **Instagram Reels & Videos:** 1-click public Reels extraction (serverless Polaris GraphQL) + authenticated Chrome/Edge browser-session support for age-gated & followers-only Reels on Desktop.
- **Facebook, X (Twitter), Snapchat & Pixeldrain Bypass:** Built-in extractors plus Pixeldrain speed-limit bypass.

### 🧩 Smart Browser Extension (Chrome, Edge & Brave)
- **Floating / Draggable "Download with Pak" Button** on YouTube, TikTok, Instagram, Facebook & video sites (with YouTube player-bar integration options).
- **Separate OS Capture Popup Window:** Select resolution, format, and filename from a compact IDM-style capture dialog while the main window stays minimized in the system tray.
- **IDM-Style Editable Auto-Capture Rules:** Customize captured file extensions (`mp4, zip, exe, apk, pdf, ...`) and excluded URL patterns in **Settings → Save & Browser**, synced live to the extension.
- **Live Media Sniffer & Magnet Link Interception:** Detects HLS (`.m3u8`), DASH (`.mpd`), direct video streams, and `magnet:` torrent links automatically.

### 🛠️ Pro Power Tools Built Right In
- **BitTorrent & Magnet Client** (Desktop Rust engine)
- **Built-in Media Converter:** Convert single files or entire folders to MP4, MP3, M4A, MKV, WebM, WAV, and more
- **Remote ZIP Inspector:** Peek inside remote `.zip` archives over HTTP and download only the files you need
- **Wi-Fi Handoff:** Send download links instantly between your PC and Android phone on the same local Wi-Fi
- **Privacy Vault (PIN-Locked):** Hide and protect sensitive downloads behind a PIN
- **Scheduler, Speed Limiter, Batch Import/Export & Clipboard Auto-Detect**

---

## 📊 How PakDM Compares

| Feature | Pak Download Manager | IDM | SnapTube / VidMate |
| :--- | :---: | :---: | :---: |
| **100% Open Source, Free & Ad-Free** | ✅ | ❌ (Paid) | ❌ (Heavy Ads) |
| **Windows + Android + macOS + Linux** | ✅ | ❌ (Windows only) | ❌ (Android only) |
| **Multi-Segment Accelerator (up to 32x)** | ✅ | ✅ | ❌ |
| **YouTube, TikTok (No Watermark), Reels, FB, X** | ✅ | ⚠️ Partial | ✅ |
| **BitTorrent / Magnet Links** | ✅ | ❌ | ❌ |
| **Built-in Media Converter & Privacy Vault** | ✅ | ❌ | ❌ |
| **Works 100% Offline (No External Servers)** | ✅ | ✅ | ❌ |

---

## 🏗️ Architecture & Building from Source

```text
├── lib/                    # Flutter UI, DownloadController, MediaService, Local IPC & OTA Updater
├── rust/
│   ├── pak-core/           # Multi-segment HTTP/HTTPS, BitTorrent/Magnet, DoH & persistence engine
│   ├── pak-ffi/            # C-ABI FFI bridge for Flutter (Windows, macOS, Linux, Android)
│   └── pak-nmhost/         # Chrome/Edge/Brave Native Messaging Host
├── extension/              # Manifest V3 Browser Companion Extension
├── android/                # Android Foreground Keep-Alive Service, MediaMuxer & Intent handler
├── windows/                # Win32 System Tray & Multi-Window host
└── packaging/windows/      # Inno Setup installer script
```

**Prerequisites:** Flutter SDK (stable) + Rust toolchain (`cargo`)

```bash
# Build Rust native engine
cd rust && cargo build --release -p pak-ffi -p pak-nmhost && cd ..

# Run tests
flutter test

# Build release app (Windows / Android)
flutter build windows --release
flutter build apk --release --split-per-abi
```

---

## 🧩 Browser Extension Setup (Chrome / Edge / Brave)

1. Install and launch **Pak Download Manager** on Windows.
2. On first launch, the **Welcome & Extension Setup Guide** appears automatically (also accessible anytime via the top-bar Extension icon).
3. Click **Setup in Chrome**, **Setup in Edge**, or **Brave** — PakDM opens the extensions page, opens the `extension` folder, and copies the exact folder path to your clipboard.
4. Enable **Developer mode** (top-right toggle) → click **Load unpacked** → press **`Ctrl + V`** → **Select Folder**.
5. The status pill in PakDM immediately turns green: **`✅ Connected!`**

---

## 🔒 Privacy & Security

- **Zero Telemetry & Zero Ads:** PakDM never tracks your downloads, never displays ads, and requires no login or cloud account.
- **100% Local Processing:** All downloads, conversions, and media extractions happen directly on your device.
- **Encrypted DNS (DoH) & Token-Protected Local IPC:** Browser-to-app communication runs strictly over `127.0.0.1` with origin checks and secure tokens; cookies are never persisted to disk.
- **Official Links:** [Privacy Policy](https://madreesdigipro.blogspot.com/p/privacy-policy.html) • [Terms of Service](https://madreesdigipro.blogspot.com/p/terms-of-service.html)

---

## 👨‍💻 Developer & Credits

Created & maintained by **Muhammad Adrees** (`madreesdigipro`)

- 💼 **Portfolio:** https://madreesdigipro.blogspot.com/
- 🤝 **Support:** https://madreesdigipro.blogspot.com/p/support.html
- ☕ **Donate:** https://madreesdigipro.blogspot.com/p/donate.html
- 📧 **Email:** adrees.saleem20222@gmail.com
- 📜 **Terms of Services:** https://madreesdigipro.blogspot.com/p/terms-of-service.html
- 🔒 **Privacy Policy:** https://madreesdigipro.blogspot.com/p/privacy-policy.html

---

<div align="center">
  <sub>Licensed under the <a href="LICENSE">MIT License</a> • Star ⭐ this repository if Pak Download Manager helps you!</sub>
</div>
