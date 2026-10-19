# TODO

<!-- PROJECT-MEMORY-KIT:GENERATED -->
## NOW

- None — audit landed: 64/64 tests green, launchd stale-argument fix verified on pdfxxx (PORT=5174).

## NEXT

- Mention the `LocalShareManagerTests` target and `Insights.swift` in AGENTS.md / ARCHITECTURE.md.
- Verify sharing from a second device/network when one is available.
- Consider proactive warning in UI when a project's default port is already bound by a system service (e.g. ControlCenter on :5000).

## LATER

- Add module memory only for important subsystems.
- Re-check Quick Tunnel persistence options (URLs change on restart).

## BLOCKED

- None recorded.

## DONE RECENTLY

- Full audit: added test target (64 tests), extracted pure helpers into Insights.swift.
- Fixed launchd stale-argument bug via syncAgents bootout+bootstrap; pdfxxx verified serving on 5174.
- Hardened corrupt projects.json recovery, redaction rules, port polling performance, stop-during-start handling.
- Release rebuild + codesign + app relaunch.
- Initialized Project Memory.
