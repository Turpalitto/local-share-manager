# Local Share Manager

A native macOS menu-bar app that turns any local dev server into a shareable link: on this Mac, over your Wi-Fi/LAN, and on the public internet.

Built with SwiftUI for macOS 14+, no Electron, no background daemon of its own — it uses per-project `launchd` agents (with a direct-process fallback) and [Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) (`cloudflared`) for public links.

[Русская версия](README.ru.md)

[![CI](https://github.com/Turpalitto/local-share-manager/actions/workflows/ci.yml/badge.svg)](https://github.com/Turpalitto/local-share-manager/actions/workflows/ci.yml)

## Features

- **One-click local sharing.** Add a project folder, the app detects the framework and package manager, picks a free port and runs the dev server in the background.
- **Three links per project:** `http://localhost:PORT` for this Mac, `http://<LAN-IP>:PORT` for devices on the same network (with QR code, native share sheet and reachability check), and a public HTTPS link.
- **Public links two ways:**
  - **Quick Tunnel** — zero setup, gives a temporary `*.trycloudflare.com` address. A new URL is issued on every tunnel start; old links are kept in a history menu.
  - **Custom domain** — bring a token from a named Cloudflare Tunnel and a hostname you control (`app.example.com`). The address stays the same across restarts.
- **Public link health checks.** The app probes the public URL every 15 seconds (headers only, never the whole page), explains `429`/`503` separately from real failures, keeps the link when the check is just a transient failure, and offers *Recheck* or *Create a new link*.
- **Dead-tunnel recovery.** A running `cloudflared` process is not proof of a working link. The app classifies tunnel health from timestamped log events, persists the endpoint per process, and recreates a dead tunnel on request.
- **Production publishing.** For Vite, Astro, Nuxt and SvelteKit projects the app can build and serve the production bundle instead of the dev server — far fewer requests and a much faster first paint through a tunnel. Stale bundles are detected and rebuilt automatically, and the project's own `build` script is respected when present.
- **Works with what you already have.** Vite, Next.js, Astro, Nuxt, SvelteKit, Vue, React, Node.js, Flutter Web, Django, FastAPI, Flask, Python, static sites, or a fully custom command.
- **Robust process supervision.** LaunchAgents keep projects alive across app quits and logins; if `launchctl` refuses to bootstrap a job, the app falls back to supervising the server/tunnel directly so sharing still works.
- **Bounded, redacted logs.** Logs rotate automatically, every in-app preview and export is redacted for tokens/passwords/keys, and a per-project log viewer has tabs for server, build, install and tunnel logs.
- **Privacy-minded defaults.** Sharing consent on first public link, a warning for database/system ports, tokens stored in a `0600` file, and LaunchAgent plists written `0600`.

## Requirements

- macOS 14 Sonoma or later
- Swift 6 toolchain (Xcode 16 or newer) to build from source
- [`cloudflared`](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) for public links:

  ```bash
  brew install cloudflared
  ```

  The app looks for `cloudflared` in `LOCALSHARE_CLOUDFLARED`, a bundled helper, `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, `/usr/bin`, and every `PATH` entry.

## Build and install

```bash
git clone https://github.com/Turpalitto/local-share-manager.git
cd local-share-manager

# Release build + install into ~/Applications + relaunch (keeps 3 newest backups)
scripts/install-app.sh
```

Other options:

```bash
scripts/build-app.sh                 # debug build of build/Local Share Manager.app
CONFIGURATION=release scripts/build-app.sh --zip
CODESIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh --zip
swift run LocalShareManager          # run straight from SwiftPM
swift test                           # unit tests
```

The app is ad-hoc signed by default. Release archives are attached to GitHub releases created from `v*` tags.

## Usage

1. Click **Add project** and choose a folder. The app proposes a name, framework, package manager, command and port — all editable.
2. Press **Start locally** to run only the local server, or **Share on the internet** to start the server, open a tunnel and copy the public link.
3. Use the card buttons to copy the LAN or public link, show a QR code, open it, or share it via the system share sheet.
4. Open the project menu (`•••`) for logs, previous public links, autostart at login, restart/rebuild, or project settings.

### Custom domain (stable public link)

1. In Cloudflare Zero Trust → **Networks → Tunnels**, create a tunnel and copy its token.
2. Add a **Public hostname** (for example `app.example.com`) pointing to `http://localhost:<your port>`.
3. In the project editor choose **Custom domain (Cloudflare Tunnel)**, paste the token and enter the hostname.

The token is stored in `~/Library/Application Support/LocalShareManager/state/tunnel-tokens.json` with `0600` permissions and passed to `cloudflared` via its LaunchAgent plist (also `0600`). The public link stays `https://<hostname>` across restarts.

## Where things live

| What | Path |
| --- | --- |
| Projects and settings | `~/Library/Application Support/LocalShareManager/projects.json` |
| Per-project state (URLs, tunnel snapshots, PIDs, tokens) | `~/Library/Application Support/LocalShareManager/state/` |
| Logs | `~/Library/Application Support/LocalShareManager/logs/` |
| LaunchAgents | `~/Library/LaunchAgents/com.localshare.*.plist` |
| Helper binary | `~/Library/Application Support/LocalShareManager/bin/LocalShareAgent` |

## Security notes

- Anything a project's web server serves becomes reachable from the internet once a public link is up. Do not publish databases, admin panels or private debug services; the app asks for confirmation and warns about well-known database/system ports.
- Log excerpts shown in the app and exported for bug reports are redacted, but raw log files on disk are not — the app warns before revealing them in Finder.
- Project start commands are user-configured shell commands executed in the project folder; dependency installation is restricted to an allowlist of package managers (`npm`, `pnpm`, `yarn`, `bun`).

## Architecture and audit

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — components, data flow and platform boundaries.
- [docs/AUDIT.md](docs/AUDIT.md) — the 2026-12 audit and the fixes shipped in 1.2.0.

## License

[MIT](LICENSE)
