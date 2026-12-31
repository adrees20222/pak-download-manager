# PakDM — Known Issues & Baseline Notes

> **Baseline:** App `v1.7.3` · Extension `v1.7.4` · Commit `fe158fd`
> **Purpose:** Concise tracker of confirmed issues queued for the next release on `debug`, so any developer or session can see current state immediately.

---

## Confirmed Open Issues (Targeted in `debug` Roadmap)

1. **Android Share Dismissal Stuck (`#06`):** Pressing Android Back or tapping outside the Share dialog can dismiss the dialog while leaving the host screen stuck instead of returning to the previous app.
2. **Android Consecutive Share Stale Popup (`#07`):** Sharing a second link right after a first share can replay or collide with the previous share state.
3. **Android Share Resets Open Browser Tabs (`#08`):** Incoming share intents on narrow mobile layout (`lib/main.dart`) can replace the active view and lose open Built-in Browser tabs.
4. **Android <15 Share Cold-Start Overhead (`#09`, `#10`):** Share flow runs behind heavy startup checks, shows an intermediate black "Preparing Download" screen, auto-opens the keyboard on prefilled URLs, and fetches social video quality sizes sequentially.
5. **Windows Standalone Capture 2nd Popup (`#02`):** `lib/widgets/popup_window_app.dart` transitions into an in-place "Download in Background" progress view after Start instead of closing cleanly once queued.
6. **Browser vs PakDM Double Popup (`#04`):** Browser Save As and PakDM Details can appear together when filename-stage ownership is not confirmed first; file-type/exclusion bypass edge case exists in `extension/background.js`.
7. **Extension Media Menu Spam & `[undefined]` Labels (`#05`):**
   - `extension/background.js` writes `kind` / `sizeBytes`, while `extension/player_button.js` reads `kindLabel` / `size`, producing `[undefined]` labels on JS-sniffed streams.
   - HLS/DASH segment chunks (`.ts` / byte-range chunks) and `2 KB` manifest sizes clutter the media dropdown.
8. **Idle Polling & Large-Queue Scroll Overhead (`#11`, `#12`):** 250ms FFI polling runs even when idle, and engine event lookups scan lists linearly instead of using a map + per-row UI notifiers.
9. **Android APK Size (`#15`):** `arm64-v8a` release APK is `40.93 MiB` (uncompressed `.so` libraries, unoptimized Rust release profile, unused `0.81 MiB` `libpak_core.so`, and R8 disabled).
10. **Windows Installer Scope (`#01`):** Currently installs per-user under `AppData` without `Program Files` default, UAC prompt, License Agreement screen, or Standard vs Clean uninstall choice.

---

## Intentional Constraints & Guardrails

- **No Remote Executable Code in Extensions:** Sync only validated JSON settings/rules between desktop app and extensions (Chrome Web Store policy compliance).
- **No `panic = "abort"` in Rust Release Profile:** Keep standard unwind safety until separately proven safe across FFI boundaries.
- **Smoothness Over Aggressive Compression:** Android APK `.so` compression will only be shipped if real-device benchmarks confirm cold-start and runtime smoothness remain solid.
- **Public Repo Privacy:** Keep all planning docs, commits, and CI logs free of personal URLs, screenshots, cookies, tokens, or signing keys.
