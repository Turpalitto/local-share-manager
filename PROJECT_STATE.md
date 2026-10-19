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

## Next priorities
- Current sharing workflow verified on this Mac. Verify access from another device/network when available. Quick Tunnels are temporary and not guaranteed persistent; At login is enabled for this project.
- Update AGENTS/ARCHITECTURE docs to mention the test target and `Insights.swift` module boundary.
