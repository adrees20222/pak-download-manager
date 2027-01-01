# PakDM — Next Release Roadmap (Performance, Stability & Polish)

> **Branch:** `debug` (under-development & planning)
> **Baseline:** App `v1.7.3` · Companion Extension `v1.7.4` · Base commit `fe158fd`
> **Goal:** Make existing features rock-solid, lightweight, smooth, and professional across Android, Windows, and Browser Extensions — no unnecessary feature bloat.

## Status Legend

- `⬜ Planned` — Approved in scope, not started yet
- `🔵 In Progress` — Currently being implemented
- `🟡 Ready to Test` — Implemented, awaiting physical/real-world verification
- `✅ Verified` — Passed automated + physical verification
- `🧪 Experiment` — Benchmarked separately; kept only if real-world smoothness improves
- `🔴 Blocked` — Waiting on a dependency or decision
- `⏭️ Deferred` — Postponed to a later cycle

---

## 18-Point Master Tracker

| ID | Area | Improvement | Priority | Stage | Status |
|---:|---|---|---:|---:|---|
| 01 | Windows | Professional `Program Files` Installer, AppData Migration & Clean Uninstall | P1 | 8 | 🟡 Ready to Test |
| 02 | Windows | Remove Standalone "Download in Background" 2nd Popup | P0 | 2 | 🟡 Ready to Test |
| 03 | Shared | Flat Category Folders (`Downloads\PakDM Video`, `PakDM Music`, etc.) | P1 | 7 | 🟡 Ready to Test |
| 04 | Extension | Browser vs PakDM Double Popup Prevention (Single Confirmed Owner) | P0 | 2 | 🟡 Ready to Test |
| 05 | Extension | Clean Media Menu (Fix `[undefined]`, Hide HLS Chunks, Clean Qualities) | P0 | 3 | 🟡 Ready to Test |
| 06 | Android | Share Dismissal Fix (Back Button & Outside Tap Never Stuck) | P0 | 5 | 🟡 Ready to Test |
| 07 | Android | Consecutive Multi-Share Handling (No Stale Popup / No Silent Drop) | P0 | 5 | 🟡 Ready to Test |
| 08 | Android | Preserve Open Built-in Browser Tabs & State During Share | P0 | 5 | 🟡 Ready to Test |
| 09 | Android | Lightweight & Compact Share Flow (Fast Startup on Android <15) | P0 | 5 | 🟡 Ready to Test |
| 10 | Android | Social Videos: Show Qualities First, Fetch Sizes in Parallel (Max 2) | P1 | 5 | 🟡 Ready to Test |
| 11 | Shared | Smart Idle Polling (Protect Scheduler, Pending Events & Battery/Wi-Fi) | P1 | 6 | 🟡 Ready to Test |
| 12 | Shared | Per-Row Progress Updates + `_byEngineId` Lookup Map (Smooth 300–1,000 Rows) | P1 | 6 | 🟡 Ready to Test |
| 13 | Shared | Lazy Browser & Adblock Init (Active on First Page, No Warm Tab Loss) | P1 | 6 | 🟡 Ready to Test |
| 14 | Shared | Bounded Media/Filename Caches + Safe Dead-Code Cleanup | P1 | 6 | 🟡 Ready to Test |
| 15 | Android | APK Size Reduction (`40.93 MiB` → Experimental `20–28 MiB`, Smoothness First) | P2 | 9 | 🟡 Ready to Test |
| 16 | Shared | Durable Queue Save Confirmation Before Closing Details Popup (All 5 Paths) | P0 | 2 | 🟡 Ready to Test |
| 17 | Extension | Future-Proof Extension Compatibility (Protocol v3, Thin Bridge, Desktop Rules) | P0 | 1 | 🟡 Ready to Test |
| 18 | All | Full Real-World Physical Verification & Regression Audit | Mandatory | 9 | 🔵 In Progress |
| 19 | Extension | Browser Manifest Compatibility Lock (Firefox MV2, Chrome/Edge/Brave MV3) | P0 | 1 | ✅ Verified |
| 20 | Docs/Code | Critical Invariant Comments & `planning/ARCHITECTURE_DECISIONS.md` | P0 | 1 | ✅ Verified |
| 21 | CI/Tests | Automated Regression Protection Tests for All Critical Invariants | P0 | 1 | ✅ Verified |

---

## Detailed Scope & Safeguards by Platform

### 1. Android (Mobile)

- **#06 · Share Dismissal (`Back` / `Close` / Outside Tap):** Unify share completion so Cancel, Android Back, and tapping outside the dialog always close cleanly and return to the previous app. Intentional navigation to Playlist Downloader or Built-in Browser keeps the app visible. Manual Add never minimizes the main app.
- **#07 · Consecutive Shares:** Clear consumed intent and guard stale async responses so sharing a second link never re-opens the first link's popup, never overwrites the new dialog, and never creates duplicate dialogs for the same link. Relaunching from the launcher never replays an old share dialog.
- **#08 · Preserve Open Browser Tabs:** Fix narrow mobile layout (`lib/main.dart`) so incoming share intents do not replace or reset existing Built-in Browser tabs, scroll state, playlist selections, or active downloads. Private tabs are never persisted to disk.
- **#09 · Lightweight & Compact Share Flow:** Detect incoming Share intent before heavy startup work (Welcome, clipboard watcher, OTA check, unnecessary browser init). Show the existing Details dialog directly without the black "Preparing Download" screen, suppress auto-opening keyboard on prefilled URLs, keep primary fields compact (Title, Quality, Size, Save Folder, Cancel/Start), and tuck Connections/SHA-256 into an expandable Advanced section. Window translucency remains an optional experiment only if smooth on low-RAM devices.
- **#10 · Parallel Social Video Sizing:** Display detected video formats immediately; fetch selected quality size first and remaining sizes in parallel (max concurrency 2) with cancellation on dismiss/URL change. Include combined audio+video size for 1080p (labeled `Approx.` when estimated). Review YouTube extractor retry behavior in `lib/services/media_service.dart`.
- **#15 · Android APK Size (`40.93 MiB` Baseline):** Benchmark each optimization separately on signed builds:
  1. Verify & remove unused `libpak_core.so` (`-0.81 MiB` per ABI).
  2. Test Rust `[profile.release]` (`opt-level`, thin LTO) and review duplicate `reqwest` dependencies (**keep `panic = "unwind"` — do NOT enable `panic = "abort"`**).
  3. Enable and test R8 minification + resource shrinking with safe keep rules.
  4. Benchmark native `.so` compression (`useLegacyPackaging = true`, theoretical `~19.9 MiB`) on real devices for cold-start speed and installed storage. **Rule:** If a slightly larger APK (`~25–30 MiB`) launches noticeably faster and smoother than a `20 MiB` compressed APK, prioritize smoothness.

### 2. Windows (Desktop)

- **#01 · Professional Installer, Migration & Clean Uninstall:**
  - Default 64-bit `C:\Program Files\Pak Download Manager` install with UAC elevation prompt and unchecked License Agreement acceptance on fresh install.
  - App itself runs as normal user; queue, settings, browser profile, and caches stay in per-user writable directories.
  - Cover smooth migration from legacy `AppData` installs, in-app updater compatibility, single uninstall entry, valid shortcuts/autostart, correct native host registry entries, and clean rollback if UAC is cancelled or setup fails.
  - Uninstaller stops only PakDM workers/tray/host cleanly (handling locked files with Retry/Cancel) and offers **Standard Uninstall** (default — keeps settings/history/resumables) vs **Clean Uninstall** (opt-in — removes PakDM app data, pending queue, private caches, temp files with clear warning). **Downloaded files are 100% preserved in both modes.**
- **#02 · Remove Standalone "Download in Background" 2nd Popup:** Remove the post-Start progress view and progress timer from `lib/widgets/popup_window_app.dart` and update `test/phase_b_reliability_test.dart`. Details dialog closes immediately after durable queue save confirmation; download runs silently in background.

### 3. Browser Extension (Chrome, Firefox, Edge, Brave)

- **#04 · Single-Owner Download Capture (No Double Popup):**
  - Separate "PakDM reachable" from "browser transfer ownership confirmed". Assign each capture a unique request ID.
  - Confirm single handler via Chrome/Edge `onDeterminingFilename` fast path and dedicated Firefox interception.
  - Respect disabled file types, excluded sites, deliberately empty lists (fix `extension/background.js` bypass), `Alt + Click` bypass (verified per browser), and hand off single-use/POST/blob unsafe links to the browser cleanly without extra probes.
  - Handle timeouts, worker sleep, crash, browser/app restart without duplicate downloads or lost files. Never modify the user's global browser Save As setting.
- **#05 · Clean Media Menu:**
  - Fix field mismatch between `extension/background.js` (`kind`, `sizeBytes`) and `extension/player_button.js` (`kindLabel`, `size`) that caused `[undefined]` labels.
  - Unify data schema and filtered list so floating button count, dropdown menu, and toolbar popup always match.
  - Filter out HLS/DASH segment chunks (`.ts`/`.m4s`), byte-range duplicates, and background preloads while preserving genuine standalone `.ts` and direct video files.
  - Never display manifest size (`2 KB`) as final video size. Prioritize active player/frame/current Reel, clear stale entries on navigation/server switch, and show 1–4 clean, human-readable quality options (or clean 1-click page/reel handoff on major social sites).
- **#17 · Future-Proof Compatibility:**
  - Keep independent app vs extension versioning and preserve Protocol v3 backward/forward compatibility (old extension + new app, and new extension + old app).
  - Keep the extension a thin, policy-compliant bridge (sync validated JSON settings/rules only — **never** load remote executable JS).
  - Measure and optimize background status polling overhead; validate across Chrome, Firefox, Edge, and Brave in one coordinated release cycle.

### 4. Shared Core (Android + Windows)

- **#03 · Flat Category Folders:** Create `PakDM Video`, `PakDM Music`, `PakDM Documents`, `PakDM Compressed`, `PakDM Programs`, `PakDM Torrents`, and `PakDM General` directly inside Windows `Downloads` / Android `Download` on demand. Preserve custom save paths, category overrides, existing completed/paused/active/scheduled paths & Android URIs, and playlist subfolders. Keep debug and production isolated.
- **#16 · Durable Queue Save Guarantee:** Never close the Details dialog until the task is durably saved to the queue. Prevent double-click duplicates; surface disk-full or write errors directly inside the Details dialog for retry.
- **#11 · Smart Idle Polling:** When truly idle (no active transfers, pending completions, or due retries), switch from 250ms polling to event-based wake / slow fallback while preserving scheduler, battery/Wi-Fi guards, and instant wake on start/resume/network change.
- **#12 · Per-Row Progress Updates:** Wire per-row notifiers into download list rows and replace linear ID scans in the engine event loop (`lib/services/download_controller.dart`) with a synchronized lookup map for smooth 300–1,000 item scrolling.
- **#13 · Lazy Browser & Adblock Initialization:** Initialize Browser and Adblock engine on first use while ensuring protection is active before the first actual page navigation. Never dispose open tabs on warm Share.
- **#14 · Bounded Caches & Cleanup:** Add size/count caps and expiry to media metadata, detected streams, and filename caches; deduplicate concurrent lookups; review and remove verified dead code safely.

---

## Recommended Extension-First 9-Stage Execution Order

1. **Stage 1 (P0):** Extension Store Consistency, Green CI, Manifest Lock, Architecture Decisions & Protocol v3 (`#17`, `#19`, `#20`, `#21`)
2. **Stage 2 (P0):** Standalone 2nd Popup Removal, Durable Queue Save (All 5 Paths), Single-Owner Capture & 90s Timeout/IDM Coexistence (`#02`, `#16`, `#04`, Safeguards A & B)
3. **Stage 3 (P0):** Clean Media Menu → Verified Playable File (`#05`)
4. **Stage 4 (P0):** Focused 4-Browser Physical Sign-Off (`Safeguards A–D`)
5. **Stage 5 (P0/P1):** Android Share 3 Confirmed Bugs + Compact Fast Share & Parallel Social Sizing (`#06–#10`)
6. **Stage 6 (P1):** Smart Idle Polling, Per-Row + `_byEngineId` Map, Lazy Browser/Shield & Bounded Caches (`#11–#14`)
7. **Stage 7 (P1):** Flat Download Folders — Windows + Android (`#03`)
8. **Stage 8 (P1):** Windows `Program Files` Installer, Migration & Clean Uninstall (`#01`) + Repeat Browser Pairing Check
9. **Stage 9 (P2 / Mandatory):** Experimental APK Size Benchmarks (`#15`) & Full Real-World Physical Verification Audit (`#18`)

---

## Branch & CI Policy

- **`main`:** Protected, stable, public releases only.
- **`debug`:** Permanent development branch; every completed phase is committed and pushed here with updated roadmap/test status.
- **CI (`.github/workflows/ci.yml`):** Runs fast verification (Flutter analyze/tests, Rust tests/Clippy, native host contract/E2E, extension syntax & package tests) on every push to `main` and `debug`. Heavy release APK/EXE builds stay local or release-triggered to keep CI fast and within quota.
- **Public Repo Hygiene:** Never commit personal screenshots, private test URLs, cookies, tokens, or signing keys.
