# PakDM — Release review and known issues

**Baseline** — [App v1.7.4](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.4) (`f2351e1`, build 48) and Companion v1.7.5. The next app and extension targets are v1.7.5 and v1.7.6 respectively. Open boxes are pending work.

The [previous checklist](https://github.com/adrees20222/pak-download-manager/blob/85a69ab83745ec4800b5ed2182a4848ab066114a/planning/KNOWN_ISSUES.md) records the original roadmap items #01–#15 and early hypotheses. Use the checks below for remaining work.

## What the release audit established

- All eight published SHA-256 digests matched the local release files. The Ed25519 manifest verified with the embedded public key. The five binaries matched their listed sizes and SHA-256 values. [Tag verification](https://github.com/adrees20222/pak-download-manager/actions/runs/53115366072) passed.
- All four APKs passed signature verification and 16 KiB ZIP alignment checks. The ARM64 signer matched v1.7.3. The three ABI sets in the universal APK each exported 25/25 expected FFI symbols and matched the split libraries. Both 64-bit ABIs passed the ELF alignment check. Runtime testing on a 16 KiB device remains open.
- The Windows installer is 15.45 MiB, down from 16.64 MiB. Its Authenticode status is `NotSigned`. The signed update manifest authenticates the download for the updater. Windows publisher signing is a separate decision.
- Chromium MV3 and Firefox MV2 ZIP hashes matched the submitted candidates. The four existing extension suites passed. The YouTube watch and Shorts adapters are present. Live playback and a correct handoff on every store/browser have not been established.
- The release includes the delayed Share sequence check, the Firefox debug ID fix, durable single-add handling, partial playlist save handling, cancellation rejection handling and the six-item media cap. The open work below covers cases outside those checks.

- [x] **Public downloads for v1.7.4** — [7a0e26d](https://github.com/adrees20222/pak-download-manager/commit/7a0e26dc283e25f74966f1428f7c20b1597b9d3c) updated the [website](https://adrees20222.github.io/pak-download-manager/) and README, download sizes, structured data and sitemap. Verified all five download links on the live site and in the published README. The recorded walkthrough still uses its v1.7.3 asset. Repeat the link check for each release.

## Fix first

- [ ] **Windows migration and uninstall** — Both the old per-user v1.7.3 executable and running Program Files v1.7.4 were present after upgrade. Browser host entries pointed to the new binaries. `CleanupLegacyAppDataUninstallEntry` removes a registration without verifying removal of old binaries. Retire only confirmed legacy install files after a successful migration. Preserve custom downloads, other profiles and rollback.
- [ ] **Windows cleanup scope** — `windows/runner/Runner.rc` and the live support directory use `com.pakdm\pak_download_manager`. The clean uninstall paths in `packaging/windows/pakdm_setup.iss` miss this queue directory. Never recursively wipe a shared support root containing debug/profile folders. Use owned paths and an exact executable allowlist. The current prefix match can include a sibling directory. Test Cancel, Standard, Clean, old autostart and elevation by a different account in a VM. `UsedUserAreasWarning=no` suppresses the warning while HKCU changes remain.

## Playlist reliability · app v1.7.5

- [ ] **Unavailable selection** — `Unselect Unavailable` acts on scan results. A successful flat scan does not guarantee transfer access. `lib/widgets/playlist_downloader_page.dart` maps non-blocked states, including login-required, to available. Preserve restricted, unknown and check-failed states separately. Keep private/deleted items out of automatic retries. A generic unavailable response cannot establish a country or copyright restriction.
- [ ] **One playlist route** — The standalone Windows media popup can still inspect a full playlist and build a `media_playlist` payload with every entry's title and URL. This path omits availability and quality. Route full playlist requests to Playlist Downloader for selection. Keep single videos from watch links with a list parameter as single videos. Compare extension, manual add and Share with the same fixture.
- [ ] **Cookie copy and HTTP 403** — In `download_launch_policy.dart`, the first existing browser DB wins. Existence does not establish readability, the intended profile or permission to use a session. `download_controller.dart` keeps the final stderr line and may hide the original failure. Separate the first error from the fallback result. Use only a user-selected authorized session. Skip an unreadable source for the batch and avoid silently switching accounts. See [yt-dlp issue 7271](https://github.com/yt-dlp/yt-dlp/issues/7271).
- [ ] **Bounded retries** — Without a JS runtime the first attempt and retry can choose the same client. Treat 403, 429, transient network failure, explicit verification and unavailable content separately. Refresh stale authorized metadata once where appropriate. Respect server backoff, require user action for verification, and pause repeated failures from the same host. Compare 2/4/8 fragments with one and two jobs on controlled media. [yt-dlp -N](https://github.com/yt-dlp/yt-dlp#download-options) controls eligible fragmented streams. It does not prove the cause of a 403.
- [ ] **Quality and partial saves** — The generic format fallback in `_startYtDlpDownload` can discard a selected height ceiling. Keep 720p at or below 720p unless the user explicitly changes it. Replace timestamp-only batch keys and URL-only success tracking with stable session, entry and format identities. Test 50 saved + 5 failed, repeated URLs, restart, Retry Failed and Scheduler. Distinguish save failures from later transfer failures.
- [ ] **Pause and resume** — The worker's unconditional staging cleanup in `finally` can remove paused partials, even though startup cleanup protects live tasks. An old worker must not remove a newer worker's process handle or staging folder. Test pause, immediate resume, restart and explicit delete with a controlled large transfer.
- [ ] **Media tool update** — `MediaService.installOrUpdateYtDlp` replaces the existing executable after an HTTP 200 without verifying the artifact. Verify an authenticated upstream release and preserve the last working binary on interruption, failed validation or replacement failure.

## Social capture · Companion v1.7.6 and app v1.7.5

- [ ] **Active post** — A simulated Facebook feed with a blob player sent the homepage with zero candidates and an earlier frame's stream with one stale candidate. A separate Reel sent its own URL. Bind candidates to the active video, frame, document and post before choosing one. Resolve the enclosing card's permalink only when unambiguous. Keep meaningful identifiers and preserve original signed stream URLs. Verify Facebook, X and Reddit separately. Regression-test existing Instagram and TikTok adapters.
- [ ] **App-only fallback** — Reject a bare feed as a video in standalone `PopupWindowApp`, manual add and Share. Explain how to open the specific post. Keep ordinary web browsing and dedicated playlist links working.
- [ ] **Media choices** — Same-path quality query variants survive deduplication but can render with identical blank quality labels. A URL-only page hook can reintroduce an MP4 rejected by response range checks. Reconcile response metadata before showing candidates. Prefer 1–4 meaningful choices for the active video. Test direct, signed, ranged, HLS and genuine standalone TS playback.
- [ ] **Handoff and recovery** — Rejected cancellation now preserves history. If the post-cancel lookup fails, the helper can still report success and request erase. Require a confirmed terminal state before cleanup. Verify one owner per transfer with Save As on/off, browser restart, 89/91-second decisions, other download managers, user bypass and non-replayable transfers. Test actual Firefox debug pairing and Chrome, Edge and Brave independently.
- [ ] **Recovery after a save error** — In `main.dart`, a storage failure sets the capture to `ERROR`, while the popup remains open and the extension can resume the browser. A repeated submit requires `PENDING_CAPTURE`. Offer a valid retry while PakDM retains ownership or disable the stale action once ownership returns to the browser. Test with an unwritable queue and a delayed response.

## Size and performance experiments

- [ ] **Android compression** — ARM64 fell from 40.93 to 34.73 MiB and universal from 110.69 to 94.36 MiB. Recompressing only the current native payloads in memory suggests about 18.34 and 46.31 MiB respectively. These are estimates. Compare identical optimized builds with and without `useLegacyPackaging`. Measure install/update, storage, cold and warm Share, RAM, smoothness and [16 KiB compatibility](https://developer.android.com/guide/practices/page-sizes) on older and modern devices before changing defaults.
- [ ] **Follow-up checks** — Retest delayed Share A → B, open tabs, flat folder preview vs actual destination, custom and playlist paths, and first navigation with Shield. Display quality before slow social size probes finish. Measure idle CPU and list rebuilds instead of equating fewer FFI calls with battery savings.

## Guardrails

- Keep Firefox MV2 and Chromium MV3 separate. Sync validated Protocol v3 settings only. Keep executable extension code bundled.
- Preserve Rust unwind behavior across FFI. Prefer stability and smoothness over a smaller APK.
- Never publish private URLs, local user paths, screenshots, cookies, tokens or signing keys. Record only redacted failure categories and aggregate counts.
