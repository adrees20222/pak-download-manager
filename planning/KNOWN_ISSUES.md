# PakDM — Known Issues & Baseline Notes

> **Baseline:** App `v1.7.4` · Extension `v1.7.5` · Commit `f2351e1`
> **Purpose:** Concise tracker of confirmed issues queued for the next release cycle on `debug`, so any developer or session can see current state immediately.

---

## Confirmed Open Issues (Queued for Next Cycle)

1. **Social Feed Inline Video Sends Homepage URL (`Extension v1.7.6` + `App v1.7.5`):**
   - **Symptom:** Clicking the floating `Download with PakDM` button on an inline video playing inside a social feed (e.g. Facebook Home Feed `https://www.facebook.com/`, Instagram Feed, X/Twitter Feed, Reddit Feed) sends the generic feed `location.href` instead of the specific video/post permalink when no direct stream is sniffed. Opening a separate Reel/Video page works normally because `location.href` is already the video permalink.
   - **Root Cause:** `extension/player_button.js` falls back directly to `location.href` when `<video>` uses MSE (`blob:...`) and `getSniffedMedia` has 0 items, without inspecting the enclosing post card DOM.
   - **Planned Fix (Extension `v1.7.6`):** Add a safe enclosing-card permalink resolver in `extension/player_button.js` (walk up to `[role="article"]` / `article` / feed unit and extract clean `/reel/`, `/videos/`, `/watch/?v=`, `story_fbid`, post timestamp link, `/status/`, `/p/`, `/comments/`, stripping tracking query params).
   - **Planned Fix (App `v1.7.5` — no extension update needed):** Add a bare homepage/feed URL guard in `MediaDownloadDialog` / `MediaService` so bare feed URLs show a clear actionable message (*"This is a feed/homepage URL, not a specific video — open the video/reel post directly"*) instead of the generic *"Login or age verification is required"* error.
2. **Android Compressed APK Experiment (`useLegacyPackaging = true` — `App v1.7.5`):**
   - **Goal:** Reduce direct GitHub APK download size further (`arm64-v8a`: `34.73 MiB` → ~`18–21 MiB`; `universal`: `94.36 MiB` → ~`50–55 MiB`) by compressing native `.so` libraries inside the APK.
   - **Benchmark Gate (Before Shipping):** Build on `debug` and physically measure on device: APK size, install time, installed storage footprint, cold-start launch time, Android 15+ 16 KB alignment compatibility, and runtime smoothness. Ship in `v1.7.5` only if physical verification passes cleanly.
3. **YouTube Large Playlist `Chrome Cookie DB Lock` & `HTTP 403` Failures (`App v1.7.5`):**
   - **Symptom:** During large YouTube playlist batches (250+ videos), items fail with `ERROR: Could not copy Chrome cookie database` (`yt-dlp/issues/7271`) or `HTTP Error 403: Forbidden`.
   - **Root Cause:**
     - `DownloadLaunchPolicy.detectAvailableCookieBrowser()` picks `chrome` first on Windows, but Chrome 127+/Edge/Brave lock `Cookies` exclusively + use App-Bound Encryption while open.
     - `download_controller.dart` runs `-N 8` per YouTube video with only a single `android_vr` fallback on `403`/bot-check and no fallback chain (`tv_embedded` / `web_safari` / `firefox` / Built-in Browser WebView cookies) when Chrome cookie copy fails.
   - **Planned Fix (`App v1.7.5` — no extension update needed):**
     - Prioritize PakDM Built-in Browser WebView cookies and unlocked `firefox` (`cookies.sqlite`) ahead of locked Chromium browsers on Windows.
     - Catch `Could not copy ... cookie database` and fall back automatically to `firefox` → `tv_embedded` / `web_safari`, surfacing a clean actionable message (*"Sign in to YouTube inside PakDM Built-in Browser"*) if auth is still required.
     - Add multi-client `403` fallback (`android_vr` → `tv_embedded` → `mweb`) and gentler YouTube playlist pacing (`-N 4` + `--sleep-requests 1`) to avoid CDN throttling and bot-checks.

---

## Resolved in `v1.7.4` (App) / `v1.7.5` (Extension)

- `#01` Windows `Program Files` installer (UAC, License Agreement, AppData migration, Standard vs Clean uninstall).
- `#02` Removed standalone 2nd "Download in Background" popup (`popup_window_app.dart`) + durable queue save.
- `#03` Flat category download folders (`PakDM Video`, `PakDM Music`, `PakDM Documents`, etc.).
- `#04` Browser vs PakDM double-popup prevention, strict capture rules, completed-download cancel safety.
- `#05` Fixed `[undefined]` media labels, filtered HLS `.ts` / byte-range / `2 KB` manifest spam, preserved standalone `.ts`.
- `#06`, `#07`, `#08`, `#09`, `#10` Android Share Back/outside-tap stuck fix, consecutive Share race fix, preserved open Browser tabs, compact Share dialog, parallel social sizing.
- `#11`, `#12`, `#13`, `#14` Smart idle polling, O(1) engine ID lookup, lazy Browser mount, 64-entry TTL media cache.
- `#15` Standard zero-tradeoff APK size reduction (`arm64-v8a`: `40.93 MiB` → `34.73 MiB`; `universal`: `110.69 MiB` → `94.36 MiB`).

---

## Intentional Constraints & Guardrails

- **No Remote Executable Code in Extensions:** Sync only validated JSON settings/rules between desktop app and extensions (Chrome Web Store policy compliance).
- **No `panic = "abort"` in Rust Release Profile:** Keep standard unwind safety until separately proven safe across FFI boundaries.
- **Smoothness Over Aggressive Compression:** Android APK `.so` compression will only be shipped if real-device benchmarks confirm cold-start and runtime smoothness remain solid.
- **Public Repo Privacy:** Keep all planning docs, commits, and CI logs free of personal URLs, screenshots, cookies, tokens, or signing keys.
