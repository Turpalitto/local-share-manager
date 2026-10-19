# Static audit and safe hardening — 2026-10-19

## Completed

- Hardened dependency installation: allowlisted package managers, fixed positional shell arguments, background execution, and no automatic start after project removal/relocation.
- Extended credential redaction to quoted JSON keys and applied it to process error/log excerpts.
- Stop the managed server agent when startup fails without a detected port conflict, preventing KeepAlive retry loops.
- Fixed external listener identification: path-component matching, configured port-window filtering, and closest-listener selection.
- Encoded unsafe project IDs for app-support/LaunchAgent paths while preserving path-safe IDs; validated/clamped configured ports and invalidated endpoint caches after configuration edits.
- Corrected UTF-8 byte-tail behavior, guarded large port search windows against overflow, cleared per-project approval/cache/URL-history state on removal, and made log clearing truncate in place to preserve LaunchAgent file descriptors.
- Stop is now rechecked after async local health and dependency-install waits to avoid starting services after a stop request.
- Added regression tests and updated architecture/state/TODO notes.
- Moved periodic process probes, Settings version lookup, and free-port preflight off the main actor. Periodic probes are limited to four concurrent projects and their results are applied only if the matching project configuration is still current.
- Added port-resolution regression tests and an explicit in-app warning before opening unredacted full log files.

## Verification

- `cc -std=c11 -Wall -Wextra -Wpedantic -fsyntax-only Sources/LocalShareAgent/main.c` passed.
- Swift/SwiftPM and macOS frameworks are absent in the Linux environment; Swift tests/builds and macOS-only behavior remain unverified.
- No app, project command, LaunchAgent, Cloudflare tunnel, or external game process was started or modified.

## Follow-up

- Run Swift tests and debug/release builds on macOS; test lifecycle changes only in an isolated setup.
- Verify process/UI behavior with `swift test` and debug/release builds on macOS. Move remaining user-triggered LaunchAgent operations off-main, make dependency installation cancellable, and evaluate log retention only after testing active LaunchAgent file-descriptor behavior.
