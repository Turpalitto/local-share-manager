# TODO

<!-- PROJECT-MEMORY-KIT:GENERATED -->
## NOW

- Run `swift test`, debug/release builds, and the new regression tests on macOS. This Linux audit environment does not have Swift/SwiftPM, so Swift validation is pending.
- Verify the new dependency installer and startup-failure cleanup in an isolated macOS test setup without touching existing user LaunchAgents or projects.

## NEXT

- Move remaining synchronous LaunchAgent operations used by start/stop/quit and keep-awake transitions behind an async process-service boundary; add injectable process abstractions and verify UI responsiveness on macOS.
- Add bounded log retention after verifying safe behavior with active LaunchAgent file descriptors; consider a redacted full-log export. The raw full-log action now warns that files may contain secrets.
- Make Stop cancel an in-progress dependency-install subprocess instead of only suppressing the subsequent server start.
- Verify LAN/public sharing from a second device/network when one is available. Quick Tunnel URLs are temporary and not guaranteed persistent.
- Consider a proactive warning when a project's default port is already bound by a system service.

## LATER

- Add module memory only for important subsystems.
- Re-check Quick Tunnel persistence options (URLs change on restart).

## BLOCKED

- Swift/macOS build and runtime verification is blocked in the current Linux environment; run it on macOS.

## DONE RECENTLY

- Static audit and hardening (2026-10-19): package-manager allowlist and off-main dependency installation; redaction for quoted JSON/error excerpts; stop failed KeepAlive startup loops and honor Stop across async waits; exact external project path/listener matching; safe project-ID path components; port validation/clamping; stale-cache invalidation; byte-correct log tails; in-place log clearing; allocator overflow safety; per-project approval/cache/URL-history cleanup.
- Added regression tests for the new pure logic. C helper passes `cc -std=c11 -Wall -Wextra -Wpedantic -fsyntax-only`.
- Full audit on 2026-09-26: added test target (64 tests), extracted pure helpers into `Insights.swift`.
- Fixed launchd stale-argument bug via `syncAgents` bootout+bootstrap; pdfxxx verified serving on 5174.
- Hardened corrupt `projects.json` recovery, prior redaction rules, port polling performance, and stop-during-start handling.
- Release rebuild + codesign + app relaunch (historical verification).
- Initialized Project Memory.
