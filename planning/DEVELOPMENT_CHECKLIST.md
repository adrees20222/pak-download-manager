# PakDM · Stability work on `debug`

Reference [31 issues and acceptance criteria](KNOWN_ISSUES.md) · App 1.7.5+49 · Companion 1.7.6 · baseline `9a2e8fe`.
Development and verification are separate. Debug builds and checks are now authorized. Record the tested scope in the results below. No signing, publishing or changes to main. Do not mark acceptance boxes complete from source edits alone.

| Phase | Source work | KI | Scope and follow-up |
|---|---|---|---|
| 0 | Prepared · untested | Baseline | Baseline frozen. Compare single, 55 and 501 entries, partial resume, PDF and ZIP. Measure first usable frame, success count, memory, CPU, installed and transfer sizes later. |
| 1 | Prepared · untested | 27, 01, 04, 03, 02, 12, 13 | Windows profile and startup errors, scoped one-time visible playlist import, site cleanup, retry reasons and verification holds. No raw cookie export to media workers. Restricted transfers still depend on supported access. Installed Windows checks pending. |
| 2 | Prepared · untested | 07, 22, 06, 11 | Playlist window acknowledgement and deduplication, progressive rows, selection tracking, explicit partial results. Check repeat positions and library continuation support on physical devices. |
| 3 | Prepared · untested | 23, 24, 10 | Shared video ceiling and audio selection, guest request coalescing and expiry, per-item estimate keys and totals. Verify output height, missing audio, expiry and cancellation later. |
| 4 | Prepared · untested | 20 | Preserve private HLS and HTTP checkpoints. Guard ranges, source changes, restart confirmation and cross-volume publication. Included the four new requests in phase 7. Corrected browser initialization declaration found by analyzer. |
| 5 | Prepared · untested | 15, 16 | Node handoff including seven filename-gate scenarios, media contract, detector and reconnect suites passed locally. Browser UI, store versions and server behavior remain independent checks. |
| 6 | Prepared · untested | 05, 08, 09, 25 | Independent limits and debug-only job, fragment, adaptive pacing and serial merge controls. Failed audio merge keeps original video. Defaults unchanged pending measurements. |
| 7 | Prepared · untested | 26, 28–31 | Single idle timer, row progress and persisted order. Filter guide, desktop columns, Windows copy drag and Android read-only file sharing. Verify picker, drag targets and scoped URIs on devices. |
| 8 | Prepared · untested | 18 | Bounded asynchronous sizes in Details, Share handoff before Welcome, preserve paused MediaStore records on Android. Android 12–14 hardware still required for version-specific timing. |
| 9 | Pending | 14, 17, 19, 21 | <!-- phase9 --> |

Use isolated accounts and authorized fixtures for later comparison. Keep URLs, session data and personal paths out of results. Record old/new commit, build mode, OS, browser, device, repeat count, observed outcome and failures. Separate code inspection from physical results. Keep baseline and candidate on the same settings and hardware.
