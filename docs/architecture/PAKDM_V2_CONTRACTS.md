# PakDM v2.1 — Phase 0 Architectural Contracts & Specifications

This document defines the non-negotiable engineering contracts, state machines, security boundaries, and OS compatibility rules for PakDM v2.0 before implementation begins.

---

## 1. Global Download Lifecycle & Interruption Reasons

**Authoritative Owner:** `rust/pak-core` owns all task state transitions and persists them transactionally in **SQLite (WAL mode)**. Flutter UI is a pure observer reading state snapshots/events.

### `DownloadState`
- `Queued` — Waiting for scheduler slot or user start.
- `Probing` — Initial `Range: bytes=0-0` / `HEAD` probe to resolve `DownloadIdentity`.
- `Downloading` — Active HTTP/HTTPS/Torrent/Media transfer.
- `Paused` — Stopped by user or policy; partial `.pak.part` + segment offsets preserved.
- `RefreshingLink` — Expired URL detected (`403`/`410`); awaiting fresh signed URL from browser/extractor.
- `Verifying` — Running post-transfer size, SHA-256/BLAKE3, or muxing/scan step.
- `Completed` — Atomically renamed from `.pak.part` to final destination; trust state recorded.
- `Failed(InterruptionReason)` — Stopped with explicit structured reason.

### `InterruptionReason`
- `NetworkLost` / `Timeout` — Eligible for bounded exponential backoff + jitter.
- `RateLimited { retry_after_secs }` — Respect server `Retry-After` header.
- `ServerTransient { status }` (`500`, `502`, `503`) — Bounded backoff retry.
- `AuthRequired` (`401`) — Prompt user/browser for credentials; do not retry blindly.
- `ForbiddenOrExpired` (`403`, `410`) — Diagnose policy vs. expired signed URL; trigger `Refresh Link` flow.
- `NotFound` (`404`) — Do not retry blindly; offer `Archive & Mirror Finder`.
- `ServerChangedFile` — `ETag` / `Last-Modified` / `total_size` mismatch on resume; block unsafe merge and offer restart.
- `DiskFull` / `StoragePermissionDenied` — Stop immediately; never retry network.
- `ChecksumMismatch` — Quarantine/flag file; never mark `Checksum Matched`.

---

## 2. `DownloadIdentity` & Safe Resume Contract

Every resumable task records:
- `canonical_url` & `final_url` (post-redirect)
- `total_size: Option<u64>`
- `etag: Option<String>` + `is_weak_etag: bool` (`W/"..."` cannot be used for byte-range `If-Range` guarantees!)
- `last_modified: Option<String>`
- `accept_ranges: bool`

### Resume Rules
1. Only strong ETags (`!etag.starts_with("W/")`) or `Last-Modified` may be sent in `If-Range`.
2. If server responds `206 Partial Content`: verify `Content-Range` total matches `total_size` before writing to `.pak.part`.
3. If server responds `200 OK` when `Range` was requested: server ignored `Range` or file changed; **abort range append** and offer restart from byte `0`.
4. If server responds `416 Range Not Satisfiable`: re-probe `DownloadIdentity`; if file size shrank or changed, fail with `ServerChangedFile`.
5. **Expired URL Refresh:** A refreshed URL may resume the existing `.pak.part` **only** if `total_size` matches and (when available) strong `ETag` / `Last-Modified` or initial block hash matches.

---

## 3. Android Scoped Storage FD Ownership & Background Lifecycle

### File Descriptor (`ParcelFileDescriptor.detachFd()`) Contract
1. **Who opens:** Kotlin/Android layer opens the target file in `Downloads/PakDM/` via `MediaStore` / SAF `ContentResolver.openFileDescriptor(uri, "rw")` (or direct path when permitted) and passes `detachFd()` (`int raw_fd`) + `supports_random_access` probe result to Rust via `pak-ffi`.
2. **Ownership:** `detachFd()` transfers **sole ownership** of `raw_fd` to Rust (`std::os::fd::OwnedFd`). Kotlin/Dart must **never** close the FD after `detachFd()`.
3. **Cleanup:** Rust wraps `OwnedFd` in an RAII struct so pause, cancel, error, or panic always closes the FD cleanly.
4. **SAF Random-Access Guard:** Before spawning multi-connection positional writes, `pak-core` tests `seek` + `write` on the FD; if the provider rejects random-access seek, `pak-core` automatically falls back to single-stream sequential writes.
5. **Process Death:** If Android kills the process mid-download, the OS closes all FDs automatically; on restart, `pak-core` reads the last committed SQLite segment offsets and re-requests a fresh FD from Kotlin.

### Android 14 / 15 / 16+ Background Survival
- Target Android **User-Initiated Data Transfer** jobs (`JobInfo.Builder.setUserInitiated(true)`) + Foreground Service with **Pause / Resume / Cancel** notification actions.
- Respect Android 15+ `dataSync` 6-hour/24h quota by pausing/handing off cleanly rather than crashing.
- Acquire `WakeLock` / `WifiLock` **only** while active transfers are running; release immediately on pause/completion/idle.

---

## 4. Authoritative SQLite (WAL) & Migration Contract

- **Engine DB (`pakdm_engine.db`):** SQLite in `WAL` mode, stored in local app-private storage (never on network shares).
- **Tables:** `tasks`, `segments`, `domain_profiles` (learned concurrency/retry stats), `diagnostics_events`, `history_fingerprints`.
- **One-Time Atomic Migration:** On first v2 launch, import existing `downloads_ui.json` and Rust `AppStateFile` inside a single SQLite transaction, keeping `.bak` backups for safe rollback.

---

## 5. Unified Proxy & DNS Specification

All network layers must read from one `NetworkConfig` (`System`, `Http`, `Socks5`, `Auth`, `PerDomain`, `DoH`):
- **Rust HTTP (`reqwest`):** Explicit `reqwest::Proxy` + custom DNS resolver.
- **Rust Torrent (`librqbit`):** SOCKS5 / HTTP proxy configuration where supported; warn clearly if a mode cannot be proxied.
- **Built-in Browser (`WebView2` / Android `WebView`):** Apply platform proxy flags (`ProxyConfigCompat` on Android, `CoreWebView2EnvironmentOptions` on Windows).
- **External Tools (`yt-dlp` / `ffmpeg`):** Pass `--proxy` / `http_proxy` env vars explicitly.

---

## 6. Security & Threat Model Summary

1. **Redacted Diagnostics:** Exported logs strip `Cookie`, `Authorization`, `Set-Cookie`, and sensitive query parameters (`token`, `sig`, `key`, `auth`, `expires`, `X-Amz-*`) by default.
2. **Local Web Remote & QR Pairing:** LAN-bound only (`192.168.x.x` / `10.x.x.x`), 256-bit cryptographically random pairing tokens (never a default PIN), strict `Origin` & `Host` header validation, per-IP rate limiting, device revocation list, separate explicit authorization for `Shutdown/Sleep`, and zero access to cookies or arbitrary filesystem paths.
3. **Declarative Ed25519 Rules:** Site rules contain only declarative JSON (URL patterns, MIME filters, CSS/JSON selectors) — **zero executable JS/DEX** — validated with Ed25519 signature, schema check, and monotonic version counter (anti-rollback).
4. **Archive Auto-Extract Guard:** Enforce max uncompressed size, max file count, Zip-bomb ratio limit, path-traversal (`..`) rejection, and symlink rejection before writing any file.

---

## 7. OS Feature Compatibility Matrix

| Capability | Windows | macOS | Linux | Android |
| :--- | :--- | :--- | :--- | :--- |
| Rust `pak-core` Multi-Segment + Torrents | Yes | Yes | Yes | Yes (Phase 1) |
| True Separate OS Windows | Yes | Yes | Yes | Mobile Single-Screen |
| Native Alerts + Sound (`MessageBeep` / Toast) | Yes | Native Notification | Native Notification | Foreground Notification |
| Built-In Browser + Network Sniffer | `WebView2` (CDP) | `WKWebView` | Extension Recommended | `Chromium WebView` (`shouldInterceptRequest`) |
| External Browser Extension (`MV3` + `pak-nmhost`) | Yes | Yes | Yes | N/A (Share Sheet + Browser) |
| Media Muxing & Conversion | `ffmpeg` + `yt-dlp` | `ffmpeg` + `yt-dlp` | `ffmpeg` + `yt-dlp` | Minimal Native Muxer + Audio Converter |
