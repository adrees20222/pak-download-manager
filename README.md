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

### ⚡ Unified Rust Download Engine (`pak-core`) — Desktop & Android
- **Up to 32 Dynamic Work-Stealing Connections:** Adaptive HTTP/HTTPS segmented downloading with live per-segment progress bars, connection reuse, and automatic fallback to single-stream transfers when servers don't support `Range`.
- **Android Native FFI & Background Survival:** Runs the same Rust `pak-core` engine on Android via `OwnedFd` positional writes, `DownloadKeepAliveService` foreground notifications (`Pause` / `Stop` actions), and `WifiLock` so downloads keep running reliably when your screen is off.
- **Crash-Safe SQLite WAL Persistence & `DownloadIdentity` ETag Guard:** Stores chunk offsets, validators (`ETag` / `Last-Modified`), and state transitions in SQLite WAL so interrupted downloads never corrupt or silently merge mismatched file versions.
- **Smart Duplicate Handling & Organized Folders:** Auto-renames duplicates (`video (1).mp4`, `video (2).mp4`), saves cleanly into **`Downloads/PakDM`** on Windows & Android, and refreshes the Android Media Gallery automatically.

### 🌐 Built-in Multi-Tab Ad-Blocking Browser & Universal Media Sniffer
- **Real Multi-Tab Browser:** Browse YouTube, Instagram, TikTok, Facebook, X, and any website directly inside PakDM with host-level ad/tracker blocking and centered Quick Sites.
- **Automatic SPA Video Detection:** Detects URL changes inside single-page apps (YouTube, Instagram) via `onUpdateVisitedHistory` without requiring manual page refreshes, updating the floating download button instantly.
- **Retry with Resolution & File Size Picker:** Retrying any failed social/video download automatically re-opens the resolution and file-size selector so you can pick a fresh stream or quality without losing control.

### 🎬 All-in-One Social Video, Shorts, Reels & Playlist Downloader
- **YouTube Videos, Shorts & Full Playlists:** Resolution & file-size preview (`2160p`–`360p`), VLC-style codec tags (`H.264`, `VP9`, `AV1`, `AAC`), direct **MP3 / M4A Audio-Only** extraction, and automatic **VISIONOS HLS + `YoutubeExplode` fallback** for `403`/`404` resilience.
- **TikTok Watermark-Free Downloader:** Instant HD no-watermark MP4 and MP3 audio extraction.
- **Instagram Reels & Videos:** 1-click public Reels extraction (serverless Polaris GraphQL) + authenticated browser-session support for restricted Reels.
- **Facebook, X (Twitter), Snapchat & Pixeldrain Bypass:** Built-in extractors plus Pixeldrain speed-limit bypass.

### 🪟 Native Windows Multi-Window UX & Smart Browser Extension
- **Native Multi-Window Desktop Experience:** Separate OS windows for **Capture Popups**, **Pooled Active Transfers**, and the **Floating Drop Bubble**, plus native Windows `MessageBeep` sound alerts and tray balloon notifications.
- **Smart Browser Companion (Chrome, Edge & Brave):** Floating/draggable "Download with Pak" button, YouTube player-bar integration, live IDM-style auto-capture extension & exclusion rules synced over local IPC, and `magnet:` torrent interception.

### 🛡️ Verification, Security & Pro Power Tools
- **BLAKE3 & SHA-256 File Verifier + Zip-Bomb Guard:** Verify downloaded file checksums in-app and inspect/extract `.zip` archives safely with path-traversal and decompression-ratio protection.
- **BitTorrent & Magnet Client** (Desktop Rust engine) + **Batch Wildcard Grabber** (`[01-20]`, `{a,b,c}`).
- **Local Web Remote & LAN Cache:** Control PC downloads from any phone or tablet on your Wi-Fi via a 256-bit token-secured web remote, or share cached files over LAN.
- **Built-in Media Converter, Remote ZIP Inspector, Wi-Fi Handoff, Privacy Vault (PIN-Locked) & Scheduler.**

---

## 📊 How PakDM Compares

| Feature | Pak Download Manager | IDM | FDM / Motrix | SnapTube / VidMate |
| :--- | :---: | :---: | :---: | :---: |
| **100% Open Source, Free & Ad-Free** | ✅ | ❌ (Paid) | ✅ | ❌ (Heavy Ads) |
| **Cross-Platform (Windows + Android + macOS + Linux)** | ✅ | ❌ (Windows only) | ⚠️ (Desktop / partial) | ❌ (Android only) |
| **Unified Rust Multi-Segment Engine (up to 32x)** | ✅ | ✅ | ✅ (`aria2` / custom) | ❌ |
| **Crash-Safe SQLite WAL + ETag Identity Guard** | ✅ | ⚠️ | ⚠️ | ❌ |
| **Built-in Multi-Tab Ad-Blocking Browser + SPA Sniffer** | ✅ | ❌ (Extension only) | ❌ | ⚠️ (Ad-heavy WebView) |
| **YouTube, TikTok (No Watermark), Reels, FB, X & Playlists** | ✅ | ⚠️ (No watermark removal / playlists) | ❌ | ✅ |
| **Retry Failed Video with Fresh Resolution & Size Picker** | ✅ | ❌ | ❌ | ⚠️ |
| **BitTorrent & Magnet Links** | ✅ | ❌ | ✅ | ❌ |
| **BLAKE3 / SHA-256 Verifier & Zip-Bomb Guard** | ✅ | ❌ | ❌ | ❌ |
| **Local Web Remote, LAN Cache & Phone ↔ PC Wi-Fi Handoff** | ✅ | ❌ | ❌ | ❌ |
| **Built-in Media Converter, Remote ZIP & PIN Privacy Vault** | ✅ | ❌ | ❌ | ⚠️ (Vault only) |
| **100% Offline & Serverless (No External Tracking)** | ✅ | ✅ | ✅ | ❌ |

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
