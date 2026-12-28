<div align="center">

# ⚡ Pak Download Manager (PakDM)

### Ultra-Fast, Lightweight, Privacy-First Cross-Platform Download Manager & All-in-One Social Video Downloader

**Windows • Android • Chrome / Edge / Brave / Firefox Extension**

[![Latest Release](https://img.shields.io/github/v/release/adrees20222/pak-download-manager?style=for-the-badge&color=0E7C5B&label=Latest%20Release)](https://github.com/adrees20222/pak-download-manager/releases/latest)
[![Total Downloads](https://img.shields.io/github/downloads/adrees20222/pak-download-manager/total?style=for-the-badge&color=1D6F42&label=Downloads)](https://github.com/adrees20222/pak-download-manager/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-0E7C5B?style=for-the-badge)](LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-Windows%20%7C%20Android-0E7C5B?style=for-the-badge)](#download-installers)
[![Offline First](https://img.shields.io/badge/100%25%20Offline-Zero%20Ads%20%7C%20Zero%20Tracking-2E7D32?style=for-the-badge)](#privacy--security)

**One open-source, lightweight app combining multi-segment acceleration, social video & playlist downloading, an ad-blocking built-in browser, and BitTorrent/Magnet support — 100% Free, Ad-Free, Offline-First.**

[⬇️ Download Latest Release (v1.7.1)](https://github.com/adrees20222/pak-download-manager/releases/latest) • [🌐 Website](https://adrees20222.github.io/pak-download-manager/) • [🦊 Firefox Add-on](https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/) • [🧩 Chrome Web Store](https://chromewebstore.google.com/detail/bcpicljackaecniooofmfemkpndmodkb) • [🌀 Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/nfedpliaohoipmcjbbfmokdbkjljgckl) • [🎬 Watch Demo Video](#-demo--walkthrough-video) • [🤝 Support](https://madreesdigipro.blogspot.com/p/support.html) • [☕ Donate](https://madreesdigipro.blogspot.com/p/donate.html)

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

**Pak Download Manager (PakDM)** is a modern, open-source, high-speed download accelerator and all-in-one social media downloader built with a **native Rust multi-segment engine** (`pak-core` / `pak-ffi`) and **Flutter UI**. Designed to be ultra-lightweight, completely ad-free, and fully offline (no third-party servers, no accounts, no tracking), PakDM focuses natively on **Windows and Android**.

Whether you want to accelerate large files with up to **32 parallel connections**, grab **watermark-free TikTok videos**, save **YouTube videos, Shorts, playlists & MP3/M4A audio**, download **Instagram Reels, Facebook & X/Twitter videos**, or download **BitTorrent / Magnet links** — PakDM handles everything in one clean interface.

---

## ⬇️ Download Installers

Choose the installer for your device from the **[Latest Release (v1.7.1)](https://github.com/adrees20222/pak-download-manager/releases/latest)**:

| Platform | File / Store Link | Best For |
| :--- | :--- | :--- |
| **🪟 Windows (64-bit)** | `PakDownloadManager-Setup-v1.7.1.exe` | Full Windows installer (Rust engine, pre-authorized Store + Full Native Host, VC++/WebView2 checks, System Tray & Full Extension) |
| **🤖 Android (Recommended)** | `pakdm-android-arm64-v8a-v1.7.1.apk` | Most modern 64-bit Android phones |
| **🤖 Android (Universal)** | `pakdm-android-universal-v1.7.1.apk` | All-in-one APK compatible with every Android CPU architecture |
| **🤖 Android (32-bit)** | `pakdm-android-armeabi-v7a-v1.7.1.apk` | Older 32-bit Android smartphones |
| **🤖 Android (x86_64)** | `pakdm-android-x86_64-v1.7.1.apk` | Android tablets, Chromebooks & emulators |
| **🦊 Firefox Add-on** | [Firefox Add-ons Store (approved v1.7.1)](https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/) / `pakdm-firefox-v1.7.1.zip` | Official signed Mozilla Firefox Companion (auto-connect) |
| **🛒 Chrome Web Store** | [Chrome Web Store](https://chromewebstore.google.com/detail/bcpicljackaecniooofmfemkpndmodkb) / `pakdm-extension-chrome-store-v1.7.1.zip` | Official Companion Bridge (pre-authorized ID `bcpicljackaecniooofmfemkpndmodkb`) |
| **🌀 Microsoft Edge Add-ons** | [Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/nfedpliaohoipmcjbbfmokdbkjljgckl) / `pakdm-extension-edge-store-v1.7.1.zip` | Official Edge Companion Bridge (pre-authorized ID `nfedpliaohoipmcjbbfmokdbkjljgckl`) |
| **🧩 Browser Extension (Full Edition)** | `pakdm-extension-v1.7.1.zip` | Full Power Chromium Companion for Chrome, Edge & Brave (auto-connect fixed ID, Capture Popup, video player pill, TikTok/IG/Pixeldrain & stream sniffer) |

> **Platform Focus:** Active development and OTA updates focus on **Windows (64-bit)** and **Android**. Historical desktop archives from earlier releases remain available on the [Releases page](https://github.com/adrees20222/pak-download-manager/releases).
>
> **Cryptographically Verified Automatic Updates (OTA):** Both Windows and Android verify Ed25519-signed release manifests, exact byte sizes, and SHA-256 digests before launching any update. Every release also publishes `SHA256SUMS.txt`.

---

## ✨ Key Features

### ⚡ Unified Rust Download Engine (`pak-core`) — Desktop & Android
- **Up to 32 Dynamic Work-Stealing Connections:** Adaptive HTTP/HTTPS segmented downloading with live per-segment progress bars, connection reuse, and automatic fallback to single-stream transfers when servers don't support `Range`.
- **Android Native FFI & Background Survival:** Runs the same Rust `pak-core` engine on Android via `OwnedFd` positional writes, `DownloadKeepAliveService` foreground notifications (**Pause All** cleanly checkpoints active downloads; **Open** brings the app forward), and leak-free `WakeLock`/`WifiLock` management.
- **Durable SQLite WAL Checkpointing & Disk Reconciliation:** Periodically persists segment offsets (every 5s / 4 MiB and synchronously on pause/exit) alongside `DownloadIdentity` (`ETag` / `Last-Modified`), reconciling `.pak.part` files on startup/resume so crashes or server changes never silently corrupt downloads.
- **Unified Task Lifecycle:** HTTP, Social Media, BitTorrent, and Android SAF transfers route through one unified task dispatcher so queued/paused torrents preserve file selections (`onlyFiles`) and seeding limits across restarts.
- **Smart Duplicate Handling & Organized Folders:** Auto-renames duplicates (`video (1).mp4`, `video (2).mp4`), saves cleanly into **`Downloads/PakDM`** on Windows & Android, and refreshes the Android Media Gallery automatically.

### 🌐 Built-in Multi-Tab PakDM Browser (5-Layer Aggressive Shield, Bookmarks & Offline Study Bundles)
- **5-Layer Pre-Load Aggressive Shield (`adblock-rust`):** Powered by Brave's Rust EasyList engine with streamlined **Aggressive** / **Off** modes (synced globally across all open tabs), pre-load navigation/script blocking, incremental `rAF` DOM scanner, dynamic click-hijack overlay removal, and an interactive **Block Element Picker** (per-domain custom CSS rules).
- **Bookmarks Manager & Responsive Mobile Toolbar:** Save, organize, rename, and jump to favorite sites from the built-in Bookmarks bar while keeping default Quick Access shortcuts intact; compact overflow-free mobile navigation toolbar on Android phones.
- **Managed Offline Study Bundles:** Save full documentation/tutorial pages offline with live **Pause / Resume / Stop / Retry Failed** controls in the Downloads tab, shared storage budgets, immediate oversized-resource cancellation, and atomic manifest backup recovery.
- **1st-Click Magnet & Torrent Capture + SPA Detection:** Clicking any `magnet:` or `.torrent` link bypasses site click-hijack layers immediately, while automatic SPA URL watchers detect active videos on single-page apps without refreshing.

### 🎬 Dedicated Playlist Downloader & Smart Media Engine
- **Full-Screen Playlist Downloader (Windows & Android):** Dedicated sidebar screen with fast metadata inspection, keyword search, **`From # – To #` range selection**, `Select All / New / Invert`, **Video (`MP4`)** / **Audio (`M4A` fast default, optional `MP3`)**, `Subfolder`, `01 - Numbering`, `Skip downloaded`, optional Subtitles & Audio Cover/Tags, and durable session restore across restarts.
- **Universal Media Detection & Safe HLS Remux:** Multi-signal ad-vs-content stream ranker, explicit DRM classification, and fast `-c copy` HLS `.ts` → `.mp4` stream-copy remuxing with safe `.ts` fallback.
- **Resilient Active Media Detection & Pixeldrain Verification:** Single-video active viewport detection for **TikTok (No Watermark)** & **Instagram Reels**, plus **Pixeldrain** pre-download metadata inspection and official **SHA-256 verification**.

### 🧲 Built-in BitTorrent & Magnet Client (Rust `librqbit`)
- **BEP-27 Compliant Fast Metadata & Persistent DHT:** Downloads torrents and `magnet:` links with persistent DHT state caching, strict BEP-27 private-torrent compliance (no public tracker/DHT leaks on private torrents), live metadata retry timer, selective file picking preserved across restarts, sequential streaming mode, configurable seeding ratio (`0.0`–`2.0` / unlimited), and **Wi-Fi Only** protection on Android.

### 🪟 Clean Windows Desktop UX, Instant Popups & Official Browser Extensions
- **Instant Non-Blocking Capture & Progress Popup:** Capture dialogs dismiss immediately upon durable task commit and transition into a lightweight standalone progress popup (`GET /tasks/{id}/progress`) with **Run in Background**, **Open Main Window**, **Pause**, and **Cancel** controls — responsive even with 10,000+ download history items.
- **Clean Desktop UX, Silent Notifications & IDM/Mister File Types Manager:** Launches cleanly into the Windows System Tray (`--minimized`) with a left-aligned live speed indicator, silent completion notifications by default, automatic category subfolders (`Videos`, `Music`, `Compressed`, `Documents`, `Programs`, `Torrents`), and a visual File Types & Exclusions Manager (`200+` extensions, `Min KB`, `Excluded Sites`, `URL Patterns`).
- **Zero-Setup Official Browser Extensions (Firefox Approved v1.6.3 + Chrome Web Store + Full Edition):** Lightweight Manifest V3 bridge with **zero ad-blocking bloat** in the extension (all ad-blocking lives in PakDM Browser), automatic reconnect after Windows sleep/wake, durable browser-restart recovery, and pre-authorized Native Messaging for **Firefox Add-ons (`pakdm@madreesdigipro.com`)**, **Chrome Web Store (`bcpicljackaecniooofmfemkpndmodkb`)**, and the bundled **Full Edition (`kcjjckkgkokekimlblhlkkenahlifnpk`)**.

### 🛡️ Verification, Security & Pro Power Tools
- **BLAKE3 & SHA-256 File Verifier + Zip-Bomb Guard:** Verify downloaded file checksums in-app and inspect/extract `.zip` archives safely with path-traversal and decompression-ratio protection.
- **BitTorrent & Magnet Client** (Rust `librqbit` engine) + **Batch Wildcard Grabber** (`[01-20]`, `{a,b,c}`).
- **Scheduler & External Tools** (on-demand `yt-dlp` / `FFmpeg` detection & SHA-256 verified setup on desktop, plus native `MediaMuxer` on Android for automatic HD video+audio merging).

---

## 📊 How PakDM Compares

Most users have to install **3 to 4 separate apps** — a paid desktop accelerator (like IDM), a torrent client, an ad-heavy mobile video downloader (like SnapTube/VidMate), and a browser ad-blocker. **PakDM brings them together in one open-source, zero-ad package:**

| Feature | PakDM (v1.6.4) | IDM | FDM / Motrix | SnapTube / VidMate |
| :--- | :---: | :---: | :---: | :---: |
| **100% Open Source, Free & Ad-Free** | ✅ MIT License | ❌ Paid ($24.95+) | ✅ / ⚠️ | ❌ Heavy Ads & Trackers |
| **Cross-Platform (Windows + Android)** | ✅ Unified Rust Core | ❌ Windows Only | ⚠️ Desktop / Partial | ❌ Android Only |
| **Multi-Segment Rust Engine (up to 32x Connections)** | ✅ Dynamic Work-Stealing | ✅ Dynamic | ✅ (`aria2` / Custom) | ❌ Basic |
| **Durable Crash-Safe SQLite WAL + ETag Guard** | ✅ Disk-Reconciled Resume | ⚠️ | ⚠️ | ❌ |
| **Cryptographically Signed OTA Updates (Ed25519 + SHA-256)** | ✅ Verified Manifest | ⚠️ | ⚠️ | ❌ |
| **Built-in PakDM Browser (5-Layer Aggressive Shield + Element Picker)** | ✅ Bookmarks + Offline Study Bundles | ❌ Extension Only | ❌ | ⚠️ Ad-Heavy WebView |
| **YouTube Playlist Preview, Select & Smart URL Classifier** | ✅ Single-Video vs Playlist + Numbering | ❌ | ❌ | ⚠️ Basic |
| **TikTok (No Watermark), Active IG Reels, Pixeldrain SHA-256 & MP3/M4A** | ✅ Built-in | ⚠️ No Watermark Removal | ❌ | ✅ Ad-Supported |
| **Instant Non-Blocking Popup (`Run in Background` / `Open Main Window`)** | ✅ Lightweight Progress IPC | ✅ | ⚠️ | ❌ |
| **Built-in BitTorrent & Magnet Client (BEP-27 + Persistent DHT)** | ✅ Selective Files + Fast Resume + Ratio | ❌ | ✅ | ❌ |
| **1st-Click Magnet Capture in Browser** | ✅ Click-Hijack Bypass | ❌ | ⚠️ | ❌ |
| **Official Browser Companion (Firefox AMO + Chrome Store + Full Edition)** | ✅ Auto-Connect + Sleep/Wake Recovery | ✅ Capture + Video Panel | ✅ Capture Only | ❌ |
| **BLAKE3 / SHA-256 Verifier & Zip-Bomb Guard** | ✅ Built-in | ❌ | ❌ | ❌ |
| **100% Offline & Serverless (Zero Telemetry)** | ✅ Zero Tracking | ✅ | ✅ | ❌ Analytics & Ads |

---

## 🏗️ Architecture & Building from Source

```text
├── lib/                    # Flutter UI, DownloadController, MediaService, Local IPC & OTA Updater
├── rust/
│   ├── pak-core/           # Multi-segment HTTP/HTTPS, BitTorrent/Magnet, DoH & persistence engine
│   ├── pak-ffi/            # C-ABI FFI bridge for Flutter (Windows, Android)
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

## 🧩 Browser Extension Setup (Chrome / Edge / Brave / Firefox)

1. Install and launch **Pak Download Manager v1.7.1** on Windows — the installer automatically registers Native Messaging and 1-click store auto-prompt for **Chrome, Edge, Brave, and Firefox** with pre-authorized official IDs.
2. **Option A — Official Store Install (Recommended, 1-Click Auto-Connect):**
   - **Firefox (Approved v1.7.1):** Install directly from **[Firefox Add-ons](https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/)**.
   - **Chrome / Brave:** Install from **[Chrome Web Store](https://chromewebstore.google.com/detail/bcpicljackaecniooofmfemkpndmodkb)** *(pre-authorized ID `bcpicljackaecniooofmfemkpndmodkb`)*.
   - **Microsoft Edge:** Install from **[Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/nfedpliaohoipmcjbbfmokdbkjljgckl)** *(pre-authorized ID `nfedpliaohoipmcjbbfmokdbkjljgckl`)*.
3. **Option B — Bundled Full Power Edition (Chrome / Edge / Brave):**
   - Open the **Welcome & Extension Setup Guide** (top-bar Extension icon) → click **Chrome (Full)**, **Edge (Full)**, or **Brave (Full)** → enable **Developer mode** → **Load unpacked** → press **`Ctrl + V`** → **Select Folder**.
4. Done! PakDM Companion auto-connects immediately via Native Messaging (**`Connected`**) with zero manual pairing and automatically reconnects after browser restarts or system sleep/wake. *(See [Extension Privacy Policy](docs/EXTENSION_PRIVACY_POLICY.md) for full local-only disclosure.)*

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
