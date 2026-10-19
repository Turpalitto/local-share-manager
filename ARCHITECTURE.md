# Architecture

<!-- PROJECT-MEMORY-KIT:GENERATED -->

This description is based on the checked-in source and `Package.swift`. Runtime behavior that depends on macOS services has not been exercised in every environment.

## Major components

- **`LocalShareManagerApp.swift`** — SwiftUI application, main window, menu-bar UI, project editor, QR/log/settings views, and quit confirmation.
- **`ProjectModel.swift`** — project model and detection, local network address selection, app-support paths, LaunchAgent integration, `@MainActor` project store, server/tunnel lifecycle, HTTP health checks, sharing consent, and persistence.
- **`SystemProcessInspector.swift`** — immutable refresh snapshots and bounded off-main `launchctl`/`lsof`/`ps` probes, plus the `cloudflared --version` reader used by Settings.
- **`ProjectPortCommand.swift`** — port validation/allocation, selection of an in-window listener, package-manager install argument allowlist, and framework-aware port command rewriting.
- **`DependencyInstaller.swift`** — asynchronous adapter that runs an approved package-manager install off the UI actor and returns its exit result.
- **`Insights.swift`** — side-effect-light helpers for log parsing/redaction, bounded log reads, tolerant project decoding, and project-directory matching.
- **`Sources/LocalShareAgent/main.c`** — process supervisor invoked by LaunchAgents; changes to the project directory, starts the configured shell command, records the child PID, and forwards termination signals to the child process group.
- **`Tests/LocalShareManagerTests/`** — XCTest coverage for pure parsing, storage, detection, port, path-matching, and command-building logic. Tests use temporary folders where filesystem fixtures are needed.

## Data flow

1. A folder is selected in the UI. `ProjectDetector` inspects its manifests and proposes a command, framework, package manager, and default port; the user can edit the proposal.
2. `ProjectStore` persists project records as JSON under `~/Library/Application Support/LocalShareManager` and coordinates project state.
3. Starting a project writes/updates a per-project LaunchAgent plist under `~/Library/LaunchAgents`. The agent invokes `LocalShareAgent`, which runs the stored project command. Periodic refresh copies immutable project snapshots to `SystemProcessInspector`; up to four blocking process probes run off the main actor, and generation-tagged results are applied only if no lifecycle/configuration change occurred and the project path, command, and port still match.
4. Sharing starts `cloudflared` as another LaunchAgent, proxying the selected local port. The app extracts the temporary Quick Tunnel URL from its log and performs a public HTTP health check. Public sharing requires consent in the UI.
5. Runtime state, URLs, and logs are stored under the application's support directory. In-app log excerpts and copied text are redacted and bounded; LaunchAgent output files themselves are raw process logs, and the UI warns before opening them. Clearing a log truncates the file in place so an already-open LaunchAgent descriptor stays attached. Automatic log rotation remains unimplemented pending macOS verification of active LaunchAgent file-descriptor behavior.

## Runtime and platform boundaries

- The app targets macOS 14 or later and uses SwiftUI, AppKit, Darwin, `launchctl`, `lsof`, and `URLSession`.
- The checked-in package defines `LocalShareManager`, `LocalShareAgent`, and `LocalShareManagerTests` products/targets. The repository does not include an Xcode project or a complete app-bundling/release script; `Bundle.main/Contents/Helpers` indicates that helper placement is expected from an external packaging step.
- Real LaunchAgent, GUI, Wi-Fi, Cloudflare, codesigning, and app-bundle integration behavior requires macOS and is not covered by the pure unit tests.
- Project start commands intentionally execute user-configured shell text in the selected project folder. Dependency installation is separate and restricted to a small package-manager allowlist.

## Verification note

The source was statically inspected in a Linux sandbox on 2026-10-19. Swift/SwiftPM and macOS frameworks were unavailable there, so the XCTest suite and macOS build/runtime flows still require verification on macOS. The C helper passed a strict C11 syntax check after explicitly requesting POSIX.1-2008 declarations.
