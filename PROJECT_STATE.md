# Project State

## Working features
- Installed native SwiftUI Local Share Manager with separate Mac, Wi-Fi and Internet links, LAN copy/QR/ShareLink and public copy/QR/open controls.
- Game on port 5173 is now managed by its server LaunchAgent and listens on 0.0.0.0. LAN HTTP returns 200; clipboard and QR decoding checks passed.
- Current public Quick Tunnel: https://orlando-jacob-nat-materials.trycloudflare.com/ (ephemeral; changes on restart). Safari loaded the real game menu successfully.
- Intermittent public module transfer stall reproduced in Safari while local game works; logs show frequent QUIC/UDP idle timeouts. Outbound TCP 7844 is reachable; force HTTP/2 transport to prevent the stall.
- GUI and CLI pass --http-host-header localhost and --protocol http2 for Vite compatibility and reliable transport.
- Public health checks repeat every 15 seconds and require HTTP 200–399. Installed app shows Online · verified.
- Per-project tunnel stop and login autostart controls exist. Tunnel restart throttle is 3600 seconds; failed manual URL creation stops the tunnel while preserving local server.

## Test suite (2026-09-26 audit)
- `swift test` target `LocalShareManagerTests` added to Package.swift; **64 tests, all green**:
  PortAllocatorTests (8), PortCommandTests (19), LogParserTests (19), ProjectDetectorTests (12), ProjectStorageTests (5), SmokeTests (1).
- New `Sources/LocalShareManager/Insights.swift` holds pure, testable helpers: `LogParser` (EADDRINUSE/port conflict parsing incl. Python Errno 48 and uvicorn bind tuples, tunnel URL extraction, redaction, log tail), `ProjectStorage.decodeProjects` (per-record decode so one corrupt entry cannot wipe the list), `readTail` (≤128KB bounded log reads).

## Audit fixes (2026-09-26)
- **Root cause of "EADDRINUSE port 5000" on pdfxxx**: macOS ControlCenter (AirPlay receiver) holds :5000, while a stale LaunchAgent plist made launchd re-run the old `npm run dev` without `PORT=5174`. launchd keeps job definitions in memory, so rewriting the plist on disk was not picked up by `kickstart -k`.
- `syncAgents` now compares saved ProgramArguments with current settings and does **bootout + bootstrap** (not kickstart) when they differ; runs once at startup (`load`) and on `setAutostart` / `edit(syncAgents: true)`. `startServer`/`startTunnel` also bootout before bootstrap on changed arguments.
- Verified end-to-end: pdfxxx now starts with `PORT=5174 npm run dev -- --host 0.0.0.0`, binds *:5174, log shows `serving on port 5174`; ControlCenter keeps :5000 untouched.
- Corrupt `projects.json` no longer silently loses projects: falls back to per-record decode, writes `projects.corrupt-<ts>.json` backup, surfaces an error message.
- Redaction hardened: JWT/`Bearer` tails no longer leak; key/value rules redact to end of line (regression-tested).
- `externalProjectPort` cached (TTL 8s) with a single ranged `lsof -iTCP:lower-upper` instead of 41 process spawns per refresh; `updateAwake()` uses `awakeApplied` flag instead of launchctl on every tick; UI `tunnelManaged` getter reads cached state instead of shelling out.
- Stop during Start is honored: `stopRequested` breaks server/tunnel retry poll loops (no more fighting KeepAlive).
- `remove()` clears `wifiReachable`/`tunnelManaged`/`externalPortCache`/`stopRequested` entries.
- Release build recompiled, copied into `Local Share Manager.app` (Contents/MacOS + Contents/Helpers), adhoc codesigned (`codesign -v` OK), app relaunched. Game server/tunnel launchd jobs (pids 5972/6905) untouched.

## Diagnosis and constraints
- Actual Quick Tunnel provisioning POST returned 429 with Retry-After: 2011; cooldown expired and subsequent provisioning succeeded.
- Early DNS propagation delay resolved without system DNS changes.
- Vite public hostname rejection was independently reproduced as 403 and fixed through the origin Host header.
- Quick Tunnel URLs change on restart. Playwright Chrome is absent; actual UI automation via macOS events, Safari, and HTTP checks used instead. Current LAN `http://192.168.1.88:5173/` and public HTML/module returned 200. Wi-Fi copy and LAN/public QR copy matched their URLs; LAN ShareLink opened the native share sheet. Stopping the tunnel preserved the local server and made public return 530; restart restored public service. Stopping the project closed port 5173; Start Local reopened it; Start & Share recreated the public tunnel.
- Safari public end-to-end loaded the game menu at the current Quick Tunnel URL. Previously also entered level 1 via Play on a different Quick Tunnel URL; no progress was saved to the existing localhost profile.
- Autostart is enabled for both server and tunnel in project settings and LaunchAgents.
- ADR (DECISIONS.md): do not modify perepoloh-vo-dvore sources or its running server/tunnel.

## Static audit and hardening (2026-10-19)
- Dependency installation now uses an explicit package-manager allowlist and fixed positional shell arguments, runs off the main actor, and will not restart a removed or relocated project after completion.
- Log redaction now catches quoted JSON credential keys; server/tunnel failure excerpts and surfaced process errors are redacted before reaching the UI.
- Failed server startup now unloads its KeepAlive LaunchAgent to avoid an unattended restart loop.
- External-process detection now checks path-component boundaries and chooses a listener only from the intended port window, preventing a sibling-folder false match or an unrelated debug port from being shared.
- Per-project LaunchAgent/state filenames encode unsafe IDs while preserving path-safe existing IDs; invalid configured ports are constrained to `1...65535`; edit invalidates stale endpoint/health caches.
- The log tail helpers now count UTF-8 bytes and handle nonpositive limits; log clearing truncates in place so active LaunchAgent descriptors remain attached. Port allocation avoids integer overflow for very large search windows; removal clears per-project runtime approval/cache state and URL history.
- Stop requests are checked after the local HTTP wait and dependency installation, so those async operations cannot subsequently start a tunnel/server after Stop.
- Added regression tests for redaction, byte-based tails, package-manager arguments, path matching, safe path components, port validation, overflow, listener selection, and external-port cache resolution.
- Periodic `launchctl`/`lsof`/`ps` inspection now runs off the main actor with at most four concurrent probes; stale results are discarded when project path, command, or port changes. The Settings version lookup and free-port preflight also run off-main. The full-log UI action now warns that source files are unredacted.

## Verification limits (2026-10-19)
- This audit ran in Linux x86_64. Swift/SwiftPM and macOS frameworks are not installed, so XCTest, Swift builds, LaunchAgent behavior, UI responsiveness, and public/LAN sharing were not verified in this pass.
- `cc -std=c11 -Wall -Wextra -Wpedantic -fsyntax-only Sources/LocalShareAgent/main.c` passed after declaring POSIX.1-2008.
- No app, project server, Cloudflare tunnel, or real LaunchAgent was started or modified. The external game and its running services were not touched.

## Next priorities
- On macOS, run `swift test`, debug/release builds, and an isolated LaunchAgent lifecycle test before packaging. Verify access from a second device/network when available; Quick Tunnels are temporary and not guaranteed persistent.
- On macOS, verify the off-main process probes and settings version lookup; move the remaining synchronous LaunchAgent operations used by start/stop/quit and keep-awake transitions behind injectable async boundaries.
- Add bounded log retention only after validating active LaunchAgent file-descriptor behavior. The full-log UI warns that raw files are unredacted; a redacted full-log export could be added later.
- Make Stop terminate an in-progress dependency-install subprocess, not only prevent a later server start.
