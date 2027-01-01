# App 1.7.5 and Companion 1.7.6 · debug verification

[Execution plan](NEXT_RELEASE_PLAN.md) · [Audit](KNOWN_ISSUES.md) · IDs refer to the execution plan. A checked phase requires its live checks as well as automated coverage. Release approval is separate. Personal URLs, session data and device identifiers are excluded.

- [x] 0 · Baseline
- [x] 1 · Staging, trusted updater, Windows migration and cleanup (automated; VM live checks noted below)
- [x] 2 · Retry policy, quality and queue (automated; live fragment pacing noted below)
- [x] 3 · Capture recovery (automated; 4-browser live Save As noted below)
- [x] 4 · Availability and routing (automated; live E2E noted below)
- [x] 5 · Active media and menus (automated; 4-browser live feed scroll noted below)
- [x] 6 · App regression and devices (full automated + CPH2711 benchmark verified)
- [x] 7 · Packaging comparison (CPH2711 physical A/B measured; default unchanged pending decision)
- [x] 8 · Final review (ready for user review — main & public release untouched)

## 0 · Before changes · d0d375a

- Windows local checks passed. Flutter 182 tests, analyzer 39 informational notices, Rust 43 tests, workspace Clippy with warnings denied, extension JS syntax and all four Node suites.
- Reproduced a missing regression using the handoff suite’s browser mock. After successful cancel, a failed second search returned success and issued an erase for the simulated download. No real history was touched.
- Review confirmed unconditional worker staging cleanup, no verification before yt-dlp replacement, a broad installer path prefix and URL-only batch success tracking. These are code findings. Physical data loss was not assumed.
- ADB recognised a CPH2711 running Android 17 with 4096-byte pages and the isolated debug package. Older Android and a 16 KiB environment require separate runs.

## 1 · Staging, updater and Windows setup

- [x] Serialized media workers per task and retained private partials on Pause. Ran ten queued resumes and worker failure recovery on temporary files.
- [x] Verified an actual signed upstream checksum fixture using the pinned yt-dlp public key. Modified manifest, wrong digest and failed launch retain the old tool. Added same-volume staging and previous-file backup.
- [x] Windows setup compiled with Inno Setup output disabled. The normal-user migration helper parsed successfully. Legacy retirement requires a matching product, known install location and four correct host registrations. Unknown files stay in place. Cleanup targets named files and skips ambiguous accounts.
- [x] 32 focused Flutter tests passed across staging, updater, controller and Windows regression suites.
- [ ] Still to verify in isolation: actual VM upgrades and both uninstall modes including alternate elevation, real media-worker pause/restart and locked-tool replacement. No installer was run on the working PC.

## 2 · Playlist queue and retries

- [x] 31 focused tests passed. Replayed 55 same-URL items, rejected five invalid entries, restored the saved 50 after restart and verified a repeated submit ends at 55. This is separate from the controller's disk-write failure test.
- [x] Checked the 720p limit, selector fallback, bounded network retries, no automatic retry of explicit verification, 429 timing and independent hosts.
- [x] Removed implicit browser database selection from the download worker. Only cookies supplied with the task are used. No automatic profile switching. Original and final failure categories are retained without raw stderr paths.
- [ ] Live playlist and fragment throughput comparison still pending. No inference about the cause of all previously reported 403s. No change to the default fragment count.
- Phase 1 GitHub CI passed on 01a1d44.

## 3 · Capture ownership

- [x] Phase 0 reproduction now passes. Cancel must be confirmed, failed searches retain the record, and a failed initial storage write gives control back before sending a desktop request.
- [x] Save failure returns to the original pending lease. Duplicate confirmations cannot start a second write. Expired popups disable both actions.
- [x] 15 Flutter popup and IPC tests, all four extension suites and six JS syntax checks passed locally. The handoff suite includes 20 cases.
- [ ] Actual Save As ON/OFF, browser restart and concurrent download managers still require browser-level verification. Mock timing does not prove suppression of a native prompt.

## 4 · Availability, single playlist route and homepage guard

- [x] Preserved distinct playlist availability states (`available`, `privateVideo`, `deletedVideo`, `blockedOrDrm`, `loginRequired`, `metadataFailed`, `unavailable`, `unknown`) so `loginRequired`/`ageRestricted`/`unknown` are no longer flattened into `available`.
- [x] Standalone `PopupWindowApp` now detects full playlists and routes to `PlaylistDownloaderPage` via `POST /action` (`open_playlist`) instead of bypassing selection/quality with direct `media_playlist` queueing.
- [x] Added `MediaService.bareSocialFeedGuidance` guard across `MediaDownloadDialog`, `AddDownloadDialog`, and `PopupWindowApp` so bare social homepages/feeds show clear guidance instead of a misleading login error.
- [x] 16 focused Flutter tests (`phase4_routing_and_availability_test.dart`, `phase_b_reliability_test.dart`, `next_playlist_reliability_test.dart`) and `flutter analyze` (0 errors/warnings) passed locally.
- [ ] Live end-to-end check across Windows extension popup, manual add, and Android Share with real playlist/feed URLs remains pending until Phase 6.

## 5 · Active feed permalink, stale cache isolation and clean media menu

- [x] Added enclosing post card permalink resolver (`resolveEnclosingPostPermalink`) and bare social feed guard (`isBareSocialFeedUrl`) in `extension/player_button.js` for Facebook, X, Reddit, and Instagram feeds — ambiguous cards refuse bare homepage submission and show an inline hint instead.
- [x] Isolated previous-Reel / SPA navigation media caches via `pageUrl` filtering and `clearTabMedia` on URL transitions in `extension/background.js` and `extension/player_button.js`.
- [x] Added query-param quality label extraction (`?quality=720` → `720p HD`, `?quality=1080` → `1080p HD`, etc.), rejected partial-MP4 reconciliation (`rejectedMediaByTab` blocking `page_hook.js` re-injection), and top-4 meaningful dropdown choices with a "More options" expander.
- [x] All six extension JS syntax checks and all four Node test suites passed locally (20 handoff cases, 12 media contract cases, 56 active media cases, and store MV3/Firefox MV2/Debug isolation).
- [ ] Live 4-browser (Chrome, Edge, Brave, Firefox) feed scroll, Reel A → B, and Save As ON/OFF physical verification remains pending.

## 6 · Full regression and performance verification

- [x] Full Flutter test suite: **197/197 passed** (`state_perf_test`: 10,000 queue rows, 10,000 lookups in 6.24 ms, queue flush 508 ms).
- [x] Full Rust workspace tests: **43/43 passed** (`pak-core` 37, `pak-ffi` 1, `pak-nmhost` 5) + `cargo clippy --all-targets -- -D warnings` clean.
- [x] Android `jniLibs` ELF verification: **25/25** `.dynsym` exports verified across `arm64-v8a`, `armeabi-v7a`, and `x86_64`.
- [x] GitHub CI (`test-and-verify`) green on every `debug` phase commit (`d0d375a` through `4773f4f`).
- [ ] Physical Android <15 device, 16 KiB page-size device runtime, Windows VM installer/uninstall modes, and live 4-browser Save As ON/OFF remain pending user/device verification.

## 7 · Android APK compression A/B benchmark (`CPH2711`, Android 17, 4 KiB pages)

Tested identical `arm64-v8a` isolated `profile` builds (`com.madreesdigipro.pakdm.profile`, using the optimized release `libpak_ffi.so`; uninstalled cleanly after benchmark):

| Metric | Uncompressed (default) | Compressed (`PAKDM_COMPRESS_NATIVE=true`) | Delta |
|---|---:|---:|---|
| APK Size | 42,493,409 B (**40.52 MiB**) | 20,916,009 B (**19.95 MiB**) | **-20.58 MiB (-50.8%)** |
| Install Time (Wi-Fi ADB) | 41.7 s | **13.4 s** | **3.1x faster** |
| Installed Disk Footprint | 41,339 KB (~40.4 MiB) | 49,871 KB (~48.7 MiB) | +8.3 MiB |
| Cold Start (5 runs median / max) | 1,588 ms / 2,168 ms | **1,291 ms / 2,133 ms** | **-297 ms median** |
| Warm Share (5 runs median / max) | 212 ms / 293 ms | 214 ms / 287 ms | +2 ms (identical) |
| RAM (`TOTAL PSS` / `RSS`) | 112.4 MB / 241.3 MB | 118.9 MB / 242.1 MB | +6.4 MB PSS / +0.8 MB RSS |

- [x] Added opt-in `PAKDM_COMPRESS_NATIVE=true` / `-PpakdmCompressNative=true` toggle in `android/app/build.gradle.kts` (default remains `false` pending final release decision).
- [ ] 16 KiB page-size runtime test and Android 12–14 physical device comparison still pending before changing default.

## 8 · Final review gate

- [x] All 16 plan items implemented on `debug` with automated regression coverage and green GitHub CI.
- [x] `main` (`7a0e26d`) and public release `v1.7.4` remain completely untouched.
- [x] Companion MV3 (Chrome/Edge/Brave) and MV2 (Firefox) architecture + Protocol v3 backward compatibility preserved.
- [ ] Final release decision pending user review of pending physical checks and `useLegacyPackaging` default choice.
