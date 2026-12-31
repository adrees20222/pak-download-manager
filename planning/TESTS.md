# PakDM — Real-World Verification & Test Matrix (`#18`)

> **Branch:** `debug`
> **Rule:** Every phase must pass automated CI checks **and** its real-world physical verification gates before merging `debug` → `main` for a public release.

---

## 1. Automated CI Gates (Every Push to `debug` / `main`)

- [ ] `flutter analyze --no-pub --no-fatal-infos` (0 errors, 0 warnings)
- [ ] `flutter test --no-pub` (all tests pass, including updated popup reliability tests)
- [ ] `cargo test --locked --manifest-path rust/Cargo.toml --workspace`
- [ ] `cargo clippy --locked --manifest-path rust/Cargo.toml --workspace --all-targets -- -D warnings`
- [ ] Native host contract & E2E verification (`scripts/build_native_verify.py`, `test/verify_nmhost_e2e.py`)
- [ ] Extension JS syntax (`node --check`), dual-build package validation (`extension/build_packages.py`), and `.mjs` test suites

---

## 2. Android Physical Verification (Android 12–14 & 15+)

### Share Workflow & Bugs (`#06`, `#07`, `#08`, `#09`, `#10`, `#16`)
- [ ] Direct file Share → Details dialog → Start → returns cleanly to previous app; file integrity verified
- [ ] Playlist Share → Cancel / Android Back / tap outside → closes cleanly, never stuck
- [ ] Playlist Share → "Open in Playlist Downloader" → stays open on Playlist screen
- [ ] Consecutive Share (Link A then Link B) → Link B shows fresh dialog, no stale Link A popup, no duplicate dialog on same link
- [ ] Launcher reopen after Share → previous Share dialog does not replay
- [ ] Warm Share with 2 open Built-in Browser tabs → cancel/start Share → reopen PakDM → both tabs & scroll state preserved
- [ ] Cold Share on Android <15 → no black "Preparing Download" screen, no auto-opening keyboard on prefilled URL, compact Details dialog + expandable Advanced section
- [ ] Social Reel / Video Share → qualities appear immediately; sizes load in parallel (max 2); 1080p includes audio+video estimate (`Approx.`)
- [ ] Double-tap Start / Disk-full error → no duplicate task; error shown in Details dialog without closing
- [ ] Rotation, landscape, tablet layout, and first-run storage permission deny handled cleanly

### Performance & APK Size (`#11`, `#12`, `#13`, `#14`, `#15`)
- [ ] Cold & warm Share launch timings measured before vs after
- [ ] Idle CPU/battery check with 0 active downloads (scheduler + Wi-Fi/battery guard still fire)
- [ ] Scroll smoothness & RAM measured with 0, 300, and 1,000 queue items
- [ ] Built-in Browser first navigation has full Adblock protection active (lazy init)
- [ ] Signed APK comparison: fresh install, upgrade from `v1.7.3`, installed storage size, cold launch speed, 16 KB page alignment, active transfers, WebView, torrent, notifications

---

## 3. Windows Desktop Verification (`#01`, `#02`, `#03`, `#11`, `#12`, `#13`, `#14`, `#16`)

### Installer, Upgrade & Uninstall (`#01`)
- [ ] Fresh install on clean Windows VM (both admin and standard user accounts) → installs to `C:\Program Files\Pak Download Manager`
- [ ] UAC elevation prompt + unchecked License Agreement acceptance verified
- [ ] Upgrade from legacy `AppData` v1.7.3 install → single uninstall entry, preserved history/settings, valid shortcuts/autostart, working native messaging host
- [ ] In-app updater flow + UAC cancel rollback leaves previous install usable
- [ ] Standard Uninstall (default) → stops running PakDM processes cleanly; preserves settings/history and all downloaded files
- [ ] Clean Uninstall (opt-in) → warning shown; removes PakDM app data/caches/temp; preserves all downloaded files and other users' data

### Popups, Folders & Queue (`#02`, `#03`, `#16`)
- [ ] Extension capture → 1st Details popup → Start → durable queue save confirmed → closes immediately (zero "Download in Background" 2nd popup)
- [ ] Manual Add, Retry, and Playlist batch flows preserve expected behavior
- [ ] Flat category folders (`Downloads\PakDM Video`, `PakDM Music`, `PakDM Documents`, `PakDM Compressed`, `PakDM Programs`, `PakDM Torrents`, `PakDM General`) created on demand
- [ ] Legacy downloaded files, paused/active tasks, custom save folders, and playlist subfolders remain intact and clickable

---

## 4. Browser Extension Verification (`#04`, `#05`, `#17`)

Test matrix across **Chrome, Firefox, Edge, and Brave**:
- [ ] Save As ON & OFF: supported auto-capture shows **only PakDM Details** (no browser Save As double popup)
- [ ] Browser-owned flows (capture OFF, excluded site, disabled file type, `Alt + Click` bypass, single-use/POST/blob link, PakDM closed) show **only browser download** (zero PakDM popup)
- [ ] Streaming HLS/DASH sites: `.ts`/`.m4s` segments and `2 KB` manifest sizes hidden; standalone `.ts` still works; clean 1–4 quality options
- [ ] Social video/reel pages: zero `[undefined]` entries; zero 25-item byte-range spam; button count matches dropdown & toolbar; next Reel clears previous entries
- [ ] Final downloaded video verified: accurate title, `.mp4` container, full duration, audio present, seeking works
- [ ] Compatibility: old extension (`v1.7.4`) + new desktop app AND new extension + old desktop app (`v1.7.3`) both work cleanly over Protocol v3
- [ ] Disconnect, worker sleep, and browser/app restart recovery verified without duplicate or lost downloads
