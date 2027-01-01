# App 1.7.5 and Companion 1.7.6 · debug verification

[Execution plan](NEXT_RELEASE_PLAN.md) · [Audit](KNOWN_ISSUES.md) · IDs refer to the execution plan. A checked phase requires its live checks as well as automated coverage. Release approval is separate. Personal URLs, session data and device identifiers are excluded.

- [x] 0 · Baseline
- [ ] 1 · Staging, trusted updater, Windows migration and cleanup
- [ ] 2 · Retry policy, quality and queue
- [ ] 3 · Capture recovery
- [ ] 4 · Availability and routing
- [ ] 5 · Active media and menus
- [ ] 6 · App regression and devices
- [ ] 7 · Packaging comparison
- [ ] 8 · Final review

## 0 · Before changes · d0d375a

- Windows local checks passed. Flutter 182 tests, analyzer 39 informational notices, Rust 43 tests, workspace Clippy with warnings denied, extension JS syntax and all four Node suites.
- Reproduced a missing regression using the handoff suite’s browser mock. After successful cancel, a failed second search returned success and issued an erase for the simulated download. No real history was touched.
- Review confirmed unconditional worker staging cleanup, no verification before yt-dlp replacement, a broad installer path prefix and URL-only batch success tracking. These are code findings. Physical data loss was not assumed.
- ADB recognised a CPH2711 running Android 17 with 4096-byte pages and the isolated debug package. Older Android and a 16 KiB environment require separate runs.
