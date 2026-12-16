# Architecture

Local Share Manager is a SwiftUI macOS app (menu-bar + main window) packaged as a SwiftPM executable plus a small C supervisor helper. It has no server-side component; everything runs on the user's Mac.

## Components

| File | Responsibility |
| --- | --- |
| `Sources/LocalShareManager/LocalShareManagerApp.swift` | SwiftUI app, main window, project cards, editor, QR sheet, log viewer, settings, menu bar, quit confirmation. |
| `Sources/LocalShareManager/ProjectModel.swift` | `Project` model and tolerant decoding, project detection, LAN address selection, support paths, LaunchAgent plist management (`LaunchService`), and the `@MainActor` `ProjectStore` that owns lifecycle, persistence, sharing consent and public-link health. |
| `Sources/LocalShareManager/SystemProcessInspector.swift` | Off-main probes: one shared `SystemProcessSnapshot` per refresh (one `ps` table, one system-wide `lsof -Fpn` pass, one `getifaddrs`), `launchctl print` job state, tunnel process identity (PID + start time), log rotation, cloudflared version reader. |
| `Sources/LocalShareManager/TunnelLogInspector.swift` | Incremental, timestamp-scoped tunnel log parsing with a persisted `TunnelSnapshot` (endpoint, health, file ID, cursor) that survives rotation, clearing and app relaunch for the same process. |
| `Sources/LocalShareManager/CloudflaredLocator.swift` | Finds `cloudflared` across override env var, bundled helper, `~/.local/bin`, Homebrew/MacPorts prefixes and `PATH`. |
| `Sources/LocalShareManager/TunnelPlanner.swift` | Pure command-line planning for Quick Tunnels and named tunnels (token + hostname), hostname normalization and validation. |
| `Sources/LocalShareManager/TunnelTokenStore.swift` | Named-tunnel token storage in a `0600` JSON file under Application Support (in-memory double for tests). |
| `Sources/LocalShareManager/DirectJobs.swift` | Fallback supervisor: starts the server helper / `cloudflared` as direct children of the app when `launchctl bootstrap` fails. |
| `Sources/LocalShareManager/ProductionMode.swift` | Production publishing plans per framework (build command, preview command, output marker, freshness inputs), project build-script preference, build runner and failure excerpt. |
| `Sources/LocalShareManager/ProjectPortCommand.swift` | Port validation/allocation, framework-aware port rewriting, package-manager allowlist, editable framework/package-manager catalogue. |
| `Sources/LocalShareManager/DependencyInstaller.swift` | Cancellable, off-main process runner shared by dependency installation and production builds. |
| `Sources/LocalShareManager/HTTPProbe.swift` | Header-only HTTP status probe multiplexed over one long-lived `URLSession`. |
| `Sources/LocalShareManager/ApplicationMonitor.swift` | Single polling loop owned by the store, independent of window lifetime. |
| `Sources/LocalShareManager/Insights.swift` | Pure helpers: log parsing/redaction, tunnel health classification, process trees, log retention, 429 cooldown, bootstrap retry policy, tolerant project decoding, path matching, bounded tail reads. |
| `Sources/LocalShareAgent/main.c` | Process supervisor invoked by LaunchAgents: `chdir`, fork into its own process group, run the command through `/bin/zsh -lc`, write the child PID atomically, forward termination signals, escalate to SIGKILL after 4 s. Signals are blocked across fork/setpgid/sigaction so a signal cannot orphan a child holding the port. |

## Data flow

1. **Add project.** `ProjectDetector` inspects manifests (`package.json`, `pubspec.yaml`, `manage.py`, `pyproject.toml`, `requirements.txt`) and proposes framework, package manager, command and port. `ProjectStore` persists records to `~/Library/Application Support/LocalShareManager/projects.json`.
2. **Start server.** `ProjectStore` reserves a free port, rewrites the port in the command for the detected framework, optionally builds the production bundle (Vite/Astro/Nuxt/SvelteKit) and writes a per-project LaunchAgent plist that runs `LocalShareAgent <folder> <command> <pid-file>`. If `launchctl bootstrap` fails, the same helper is started as a direct child of the app.
3. **Start tunnel.** `TunnelPlanner` builds the `cloudflared` argv:
   - Quick Tunnel: `tunnel --url http://localhost:PORT --http-host-header localhost --no-autoupdate --protocol http2`.
   - Named tunnel: `tunnel --no-autoupdate --protocol http2 run --token <token>` with a stable `https://<hostname>`.

   A tunnel LaunchAgent is bootstrapped (or the process is started directly as a fallback). Quick Tunnel URLs are parsed from timestamped log lines newer than the process start time; named tunnels use the configured hostname.
4. **Monitor.** `ApplicationMonitor` calls `refresh()` every 2 s. All probes run off the main actor from one shared snapshot; stale results are rejected by a generation counter and configuration comparison. Public reachability is checked every 15 s with a header-only probe; failures keep the URL, set attention in the card and menu bar, and offer *Recheck* or *Create a new link*.
5. **Logs.** LaunchAgent output is written to per-project files under `logs/`. Files over 2 MB are rotated off-main (newest 512 KB archived as `*.previous.log`, live file truncated in place so launchd's descriptor stays attached). In-app excerpts are bounded and redacted.

## Runtime boundaries

- Requires macOS 14+, SwiftUI/AppKit, `launchctl`, `lsof`, `ps`, `getifaddrs`, `URLSession`, and `cloudflared` for public links.
- LaunchAgents persist after the app quits; direct-fallback processes are tied to the app and stop when it terminates.
- Real LaunchAgent, GUI, Wi-Fi and Cloudflare behavior cannot be fully covered by unit tests; the suite covers pure helpers, parsers, planner/validator logic, injected HTTP probes, the shared snapshot against a real local listener, the direct-process launcher, and filesystem freshness fixtures.
