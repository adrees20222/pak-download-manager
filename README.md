<div align="center">

# ⚡ Pak Download Manager (PakDM)

### Free, Open-Source & Zero-Ad Download Manager for Windows & Android

**Replace Paid Desktop Tools (IDM) & Ad-Heavy Mobile Apps (VidMate / SnapTube) with One Clean App**

[![Latest Release](https://img.shields.io/github/v/release/adrees20222/pak-download-manager?style=for-the-badge&color=0E7C5B&label=Latest%20Release)](https://github.com/adrees20222/pak-download-manager/releases/latest)
[![Total Downloads](https://img.shields.io/github/downloads/adrees20222/pak-download-manager/total?style=for-the-badge&color=1D6F42&label=Downloads)](https://github.com/adrees20222/pak-download-manager/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-0E7C5B?style=for-the-badge)](LICENSE)
[![Zero Ads](https://img.shields.io/badge/100%25%20Free-Zero%20Ads%20%7C%20Offline--First-2E7D32?style=for-the-badge)](#privacy--security)

[⬇️ Download v1.7.5](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.5) • [🌐 Website](https://adrees20222.github.io/pak-download-manager/) • [🆚 IDM Alternative](https://adrees20222.github.io/pak-download-manager/idm-alternative/) • [🧩 Chrome Web Store](https://chromewebstore.google.com/detail/bcpicljackaecniooofmfemkpndmodkb) • [🦊 Firefox Add-ons](https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/) • [🌀 Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/nfedpliaohoipmcjbbfmokdbkjljgckl) • [🤝 Support](https://madreesdigipro.blogspot.com/p/support.html) • [☕ Donate](https://madreesdigipro.blogspot.com/p/donate.html)

</div>

---

## What's new in v1.7.5

- **Half-size Android APKs.** ARM64 APK dropped to **17.60 MiB** (down from 34.73 MiB in v1.7.4 and 40.93 MiB in v1.7.3) and Universal APK dropped to **44.75 MiB** (down from 94.36 MiB), with faster cold startup verified on device.
- **Pause & resume protection.** Serialized per-task media workers preserve partial downloads on Pause and app restart; staging cleans up only on completion or explicit delete.
- **PGP-verified `yt-dlp` updates.** Tool updates now verify official OpenPGP-signed SHA-256 checksums (`SHA2-256SUMS.sig`) with atomic backup and rollback on failure.
- **Playlist reliability & quality ceilings.** Preserves selected quality ceilings (720p stays ≤720p), distinct availability states (`Sign-in Required`, `Check Failed`, `Private`, `Deleted`), per-host backoff, and stable entry identities on retry.
- **Cleaner Windows upgrade & uninstall.** Safely retires legacy AppData installs and targets exact `com.pakdm` support paths on Clean Uninstall while keeping completed downloads untouched.
- **Social feed & routing guards.** Full playlists always route to Playlist Downloader, bare social homepages show clear guidance, and **Companion v1.7.6** resolves enclosing feed post permalinks & isolates stale Reel caches.

## 🎬 Demo & Walkthrough Video (v1.7.3)

<div align="center">

<video src="https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.3/PakDM-v1.7.3-YouTube-Explainer-16x9-1080p.mp4" controls width="100%"></video>

▶️ **[Watch / Download 1080p Explainer Video (v1.7.3)](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.3/PakDM-v1.7.3-YouTube-Explainer-16x9-1080p.mp4)**

</div>

---

## 📱 Scan QR Code to Download

<div align="center">

<img src="docs/assets/pakdm-website-qr.png" alt="Scan QR Code to open PakDM Official Website" width="180" />

**Scan with your phone camera** to open **[adrees20222.github.io/pak-download-manager](https://adrees20222.github.io/pak-download-manager/)**

</div>

---

## ⚙️ How It Works (3 Simple Steps)

1. **Install PakDM v1.7.5** using the Windows installer or the Android APK for your device. When updating Android, keep the same APK variant.
2. **Send a link** using PakDM Companion in Chrome, Brave, Firefox or Edge. On Android, choose **Share → PakDM**.
3. **Check the details** and select **Start Download**. PakDM saves the task and downloads the file in the background.

---

## ✨ Key Features (At a Glance)

- **⚡ Multi-part downloads** use up to 32 connections on supported servers, with pause and resume.
- **🧩 PakDM Companion v1.7.6** resolves feed post permalinks, isolates previous-Reel caches, filters streaming fragments and shows clean quality labels.
- **📁 Pixeldrain** supports file previews and SHA-256 verification.
- **🎬 Playlist Downloader** lets you preview entries, skip known unavailable videos, select a quality and schedule a batch.
- **🛡️ Built-in browser** includes ad blocking, an element picker, bookmarks and offline study bundles.
- **🧲 Torrent Downloader** lets you select individual files from a magnet link or `.torrent` file.
- **🤖 Android Share** opens compact download details with advanced options collapsed.

---

## 📊 How PakDM Compares

| Feature | **PakDM v1.7.5** | **IDM** | **VidMate / SnapTube** |
| :--- | :---: | :---: | :---: |
| **Price & License** | ✅ **100% Free & Open Source (MIT)** | ❌ Paid ($24.95+) | ❌ Closed-Source + Heavy Ads |
| **Platforms** | ✅ **Windows PC + Android** | ❌ Windows Only | ❌ Android Only |
| **Zero Ads & Trackers** | ✅ **Zero Ads / Offline-First** | ✅ | ❌ Popups & Trackers |
| **Multi-part downloads and resume** | ✅ Built-in Rust Engine | ✅ | ❌ Basic |
| **Social Videos & Full YouTube Playlists** | ✅ Built-in (No Watermark TikTok) | ⚠️ Limited | ✅ Ad-Supported |
| **Built-in Ad-Free Browser + Element Picker** | ✅ Built-in | ❌ | ❌ Ad-Heavy Browser |
| **Dedicated BitTorrent Downloader** | ✅ Built-in (File Picker + BEP-27) | ❌ | ❌ |
| **Official Store Extensions (Chrome/Firefox/Edge)** | ✅ 1-Click Auto-Connect | ✅ | ❌ |

---

## ⬇️ Download Installers & Store Extensions

Choose a file below or [read the v1.7.5 release notes](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.5). PakDM Companion is distributed separately through the browser stores.

| Platform | File / Store Link | Notes |
| :--- | :--- | :--- |
| **🪟 Windows 10/11** | [PakDownloadManager-Setup-v1.7.5.exe](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.5/PakDownloadManager-Setup-v1.7.5.exe) | 15.77 MiB · Installs in Program Files. Requires administrator approval. |
| **🤖 Android ARM64** | [pakdm-android-arm64-v8a-v1.7.5.apk](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.5/pakdm-android-arm64-v8a-v1.7.5.apk) | 17.60 MiB · Recommended for most modern Android phones. |
| **🤖 Android ARM32** | [pakdm-android-armeabi-v7a-v1.7.5.apk](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.5/pakdm-android-armeabi-v7a-v1.7.5.apk) | 16.17 MiB · For older 32-bit ARM phones and tablets. |
| **🤖 Android x86_64** | [pakdm-android-x86_64-v1.7.5.apk](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.5/pakdm-android-x86_64-v1.7.5.apk) | 18.09 MiB · For x86_64 devices and emulators. |
| **🤖 Android Universal** | [pakdm-android-universal-v1.7.5.apk](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.5/pakdm-android-universal-v1.7.5.apk) | 44.75 MiB · Includes all three architectures. Choose this for a first install if you are unsure. |
| **🧩 Chrome / Brave** | [Chrome Web Store](https://chromewebstore.google.com/detail/bcpicljackaecniooofmfemkpndmodkb) | Official 1-click companion |
| **🦊 Firefox** | [Firefox Add-ons](https://addons.mozilla.org/en-US/firefox/addon/pak-download-manager/) | Official signed companion |
| **🌀 Microsoft Edge** | [Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/nfedpliaohoipmcjbbfmokdbkjljgckl) | Official Edge companion |

> Verify a download with the [SHA-256 checksums](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.4/SHA256SUMS.txt). The built-in updater checks the [update manifest](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.4/update-manifest.json) and its [Ed25519 signature](https://github.com/adrees20222/pak-download-manager/releases/download/v1.7.4/update-manifest.json.sig).

---

## 🏗️ Build from Source

**Prerequisites:** Flutter SDK (stable) + Rust toolchain (`cargo`)

```bash
cd rust && cargo build --release -p pak-ffi -p pak-nmhost && cd ..
flutter test
flutter build windows --release
flutter build apk --release --split-per-abi
```

---

## 🔒 Privacy & Security

- **100% Local & Offline-First:** Zero accounts, zero ads, zero telemetry.
- **Official Links:** [Website](https://adrees20222.github.io/pak-download-manager/) • [Extension Privacy Policy](docs/EXTENSION_PRIVACY_POLICY.md) • [Privacy Policy](https://madreesdigipro.blogspot.com/p/privacy-policy.html) • [Terms](https://madreesdigipro.blogspot.com/p/terms-of-service.html)

**Created & maintained by Muhammad Adrees (`madreesdigipro`) — MIT License.**
