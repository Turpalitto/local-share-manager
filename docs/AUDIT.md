# Audit and 1.2.0 improvements

Date: 2026-12-16. Scope: the whole repository (`Sources/`, `Tests/`, `scripts/`, CI), with focus on public-link publishing, universality across frameworks and stability.

## Summary

The 1.1.0 code base was already hardened in earlier passes (dead-tunnel detection, persisted tunnel state, bounded/redacted logs, off-main probing, CI and release workflows, 170 tests). This audit looked for what still prevented the app from being a universal tool with reliable public links, and fixed the gaps below.

## Findings and fixes

| # | Severity | Finding | Fix |
| --- | --- | --- | --- |
| 1 | High | `cloudflared` was only looked up at `~/.local/bin/cloudflared`, while the app itself advised `brew install cloudflared` (which installs to `/opt/homebrew/bin` or `/usr/local/bin`). Public sharing stayed unavailable for Homebrew users. | `CloudflaredLocator` searches `LOCALSHARE_CLOUDFLARED`, a bundled helper, `~/.local/bin`, Homebrew/MacPorts prefixes, `/usr/bin` and every `PATH` entry. The resolved path is shown in Settings. |
| 2 | High | If `launchctl bootstrap` failed (sandboxed/restricted environments, broken launchd state), the start failed outright and the project could not be shared. | `DirectJobRegistry` / `DirectJobLauncher` start the same server helper or `cloudflared` command as direct children of the app and report their PIDs to the inspector. LaunchAgents remain the primary mechanism; direct jobs stop with the app. |
| 3 | High | Only ephemeral Quick Tunnels were supported: every restart produced a new `trycloudflare.com` URL. There was no way to publish on a stable address. | Added a per-project **Custom domain** mode: `cloudflared tunnel --no-autoupdate --protocol http2 run --token <token>` with a configured hostname (`https://<hostname>`). Tokens are stored outside `projects.json` in a `0600` file; LaunchAgent plists are written `0600`. The editor validates token and hostname before anything starts. |
| 4 | Medium | Production publishing existed only for Vite, ignored the project's own `build` script, and freshness checks missed `.env*` and lockfiles, so a changed environment could keep serving a stale bundle. | `ProductionPlan` covers Vite, SvelteKit, Astro and Nuxt with framework-specific build/serve commands and output markers. The project's `build` script wins when present. Freshness includes `.env*`, lockfiles, `tsconfig.json` and framework config files. |
| 5 | Medium | The generic Python fallback (`python3 -m http.server 8000`) never got its port rewritten when another port was allocated, because the framework was `Python`, not `Local website`. | Port rewriting handles `http.server <port>` for both frameworks. |
| 6 | Medium | `testSharedSnapshotSeesARealListenerOfThisProcess` failed in environments where `ps` is blocked or no private `en*` address exists, making the suite red without a code defect. | The ancestry assertion runs only when the process table is available; the test skips when the environment has no LAN address. |
| 7 | Low | Share preflight started the server first and only then failed on a missing token/hostname. | `TunnelPlanner.validationError` runs before the server starts and shows a clear message. |
| 8 | Low | Public-link status text for named tunnels would stay on "Creating link…" because their log has no `trycloudflare.com` line. | The store derives the stable URL from the project configuration while the tunnel process is alive; HTTP health checks verify it as usual. |
| 9 | Low | Repository hygiene: internal notes, agent memory and machine-specific paths were mixed into the working tree, and there was no README or license for a public repository. | Public tree contains sources, tests, scripts, CI, `README.md`, `README.ru.md`, `LICENSE`, `docs/`. Internal notes are ignored locally and excluded from the public history. |

## Verified during this pass

- `swift build` (debug and release): zero warnings.
- `swift test`: **192 tests, 0 failures** (22 new tests for the locator, tunnel planner/validation, token store, production plans/freshness/build script, direct-process launcher and Python port rewriting).
- `cc -std=c11 -Wall -Wextra -Wpedantic -fsyntax-only Sources/LocalShareAgent/main.c`: clean.
- `CONFIGURATION=release scripts/build-app.sh`: bundle assembled and ad-hoc signature verified.

## Known limitations

- Quick Tunnel addresses are ephemeral by design; a stable address requires a Cloudflare named tunnel (custom domain mode).
- Custom-domain mode was verified with unit tests (command construction, validation, storage, store logic); it was not exercised against a live Cloudflare account because no token was available in this environment.
- The UI is Russian-only.
- The app is ad-hoc signed unless `CODESIGN_IDENTITY` is provided; macOS may require manual approval on first launch after download.
- Real LaunchAgent/GUI flows are not automated in CI; the suite covers pure logic and local process/HTTP seams.
