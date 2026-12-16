import Darwin
import Foundation

/// A concrete production publishing contract for one framework: what to build,
/// what to serve, which file proves the build exists and which inputs make it
/// stale.
struct ProductionPlan: Equatable, Sendable {
    let framework: String
    let buildCommand: String
    let serveCommand: String
    /// File that must exist after a successful build, relative to the root.
    let outputMarker: String
    /// Files/folders whose modification newer than the marker triggers a rebuild.
    let inputEntries: [String]
}

/// Serving a production build instead of the dev server.
///
/// Measured through a Quick Tunnel against a Vite project (mobile viewport,
/// 390×844): the dev server answered with 124 requests / 3.2 MB and the first
/// contentful paint landed at 4.7 s, because each of the ~79 modules costs a
/// full round trip. The built bundle answered with 41 requests / 2.4 MB and
/// painted at 1.6 s. The tunnel was never the bottleneck — the number of round
/// trips was.
enum ProductionMode {
    /// Frameworks with a build + preview pair the app can drive itself.
    static let supportedFrameworks: Set<String> = ["Vite", "SvelteKit", "Astro", "Nuxt"]

    /// Frameworks where `vite build` + `vite preview` is the right pair. Other
    /// frameworks need their own build/serve commands, so they keep the dev
    /// command rather than being served a stale `dist`.
    static func supports(framework: String) -> Bool { supportedFrameworks.contains(framework) }

    /// Runs the project's own Vite; never installs anything from the network.
    static func buildCommand(packageManager: String) -> String {
        "\(runner(packageManager)) vite build"
    }

    /// `--strictPort` keeps the port the manager already reserved, and binding
    /// 0.0.0.0 keeps the LAN address working alongside the tunnel.
    static func serveCommand(packageManager: String, port: Int) -> String {
        "\(runner(packageManager)) vite preview --host 0.0.0.0 --port \(port) --strictPort"
    }

    /// Serve command for any supported framework. `Vite` and `SvelteKit` share
    /// Vite's preview server.
    static func serveCommand(framework: String, packageManager: String, port: Int) -> String {
        switch framework {
        case "Astro":
            return "\(runner(packageManager)) astro preview --host 0.0.0.0 --port \(port)"
        case "Nuxt":
            return "PORT=\(port) HOST=0.0.0.0 \(runner(packageManager)) nuxt preview"
        default:
            return serveCommand(packageManager: packageManager, port: port)
        }
    }

    /// Default build command for a framework, ignoring any project script.
    static func defaultBuildCommand(framework: String, packageManager: String) -> String {
        switch framework {
        case "Astro": return "\(runner(packageManager)) astro build"
        case "Nuxt": return "\(runner(packageManager)) nuxt build"
        default: return buildCommand(packageManager: packageManager)
        }
    }

    /// Prefers the project's own `build` script when `package.json` defines
    /// one (it may run type-checking, code generation or a custom bundler),
    /// and falls back to the framework's standard toolchain command.
    static func resolvedBuildCommand(framework: String, packageManager: String, projectRoot: URL) -> String {
        if let script = packageScript(named: "build", projectRoot: projectRoot),
           !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return runScriptCommand(packageManager: packageManager, script: "build")
        }
        return defaultBuildCommand(framework: framework, packageManager: packageManager)
    }

    static func plan(framework: String, packageManager: String, port: Int, projectRoot: URL) -> ProductionPlan? {
        guard supports(framework: framework) else { return nil }
        let (marker, inputs): (String, [String])
        switch framework {
        case "Astro":
            marker = "dist/index.html"
            inputs = ["src", "public", "astro.config.mjs", "astro.config.ts", "astro.config.js", "astro.config.cjs"]
        case "Nuxt":
            marker = ".output/server/index.mjs"
            inputs = ["app", "pages", "components", "layouts", "composables", "plugins", "middleware", "server", "assets", "public",
                      "nuxt.config.ts", "nuxt.config.js", "nuxt.config.mjs"]
        case "SvelteKit":
            marker = ".svelte-kit/output/server/index.js"
            inputs = ["src", "static", "svelte.config.js", "svelte.config.ts", "vite.config.ts", "vite.config.js", "vite.config.mjs"]
        default:
            marker = "dist/index.html"
            inputs = ["src", "public", "index.html", "vite.config.ts", "vite.config.js", "vite.config.mjs"]
        }
        return ProductionPlan(
            framework: framework,
            buildCommand: resolvedBuildCommand(framework: framework, packageManager: packageManager, projectRoot: projectRoot),
            serveCommand: serveCommand(framework: framework, packageManager: packageManager, port: port),
            outputMarker: marker,
            inputEntries: inputs + sharedInputEntries
        )
    }

    /// Inputs shared by every framework. `.env*` and lockfiles change the
    /// bundle without touching `src`, and used to be missed by freshness checks.
    static let sharedInputEntries = [
        "package.json", "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb",
        "tsconfig.json", ".env", ".env.local", ".env.production", ".env.production.local"
    ]

    /// Inputs whose change makes a Vite bundle stale. Kept for compatibility;
    /// new code uses `ProductionPlan.inputEntries`.
    static let sourceEntries = ["src", "public", "index.html", "package.json", "vite.config.ts", "vite.config.js", "vite.config.mjs"]

    private static func runner(_ packageManager: String) -> String {
        switch packageManager {
        case "pnpm": return "pnpm exec"
        case "yarn": return "yarn"
        case "bun": return "bunx"
        default: return "npm exec --"
        }
    }

    private static func runScriptCommand(packageManager: String, script: String) -> String {
        switch packageManager {
        case "pnpm": return "pnpm run \(script)"
        case "yarn": return "yarn \(script)"
        case "bun": return "bun run \(script)"
        default: return "npm run \(script)"
        }
    }

    /// Reads a script body from `package.json`; nil when the file or script is absent.
    static func packageScript(named name: String, projectRoot: URL) -> String? {
        guard let data = try? Data(contentsOf: projectRoot.appendingPathComponent("package.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scripts = root["scripts"] as? [String: Any],
              let script = scripts[name] as? String else { return nil }
        return script
    }

    /// True when the bundle is missing or older than the project sources, so a
    /// share cannot silently keep serving the previous build after an edit.
    static func needsBuild(projectRoot: URL, fileManager: FileManager = .default) -> Bool {
        let fallback = ProductionPlan(
            framework: "Vite",
            buildCommand: buildCommand(packageManager: "npm"),
            serveCommand: serveCommand(packageManager: "npm", port: 5173),
            outputMarker: "dist/index.html",
            inputEntries: sourceEntries + sharedInputEntries
        )
        let plan = plan(framework: "Vite", packageManager: "npm", port: 5173, projectRoot: projectRoot) ?? fallback
        return needsBuild(projectRoot: projectRoot, plan: plan, fileManager: fileManager)
    }

    static func needsBuild(projectRoot: URL, plan: ProductionPlan, fileManager: FileManager = .default) -> Bool {
        let marker = projectRoot.appendingPathComponent(plan.outputMarker)
        guard let markerDate = modificationDate(of: marker, fileManager: fileManager) else { return true }
        guard let newest = newestModification(in: projectRoot, entries: plan.inputEntries, fileManager: fileManager) else { return false }
        return newest > markerDate
    }

    static func newestModification(in root: URL, entries: [String], fileManager: FileManager = .default) -> Date? {
        var newest: Date?
        for entry in entries {
            let url = root.appendingPathComponent(entry)
            if let date = modificationDate(of: url, fileManager: fileManager) {
                newest = max(newest ?? date, date)
            }
            guard let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let child as URL in enumerator {
                let name = child.lastPathComponent
                if name == "node_modules" || name == "dist" || name == ".git" || name == ".output" || name == ".svelte-kit" {
                    enumerator.skipDescendants()
                    continue
                }
                if let date = modificationDate(of: child, fileManager: fileManager) {
                    newest = max(newest ?? date, date)
                }
            }
        }
        return newest
    }

    private static func modificationDate(of url: URL, fileManager: FileManager) -> Date? {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

/// Runs a build step before the server starts, away from the main actor, with
/// the same cancellation handle the dependency installer uses: Stop terminates
/// a build that is already running instead of waiting for it to finish.
enum ProductionBuilder {
    static func run(
        command: String,
        projectPath: String,
        logPath: String,
        home: String,
        control: DependencyInstallControl? = nil
    ) async -> DependencyInstallResult {
        // The command is built by ProductionMode from validated values;
        // persisted project text never reaches the shell.
        await LoggedProcessRunner.run(
            shellArguments: ["-lc", command],
            preamble: "$ \(command)\n\n",
            projectPath: projectPath,
            logPath: logPath,
            home: home,
            control: control
        )
    }

    /// Last meaningful line of the build log, used to explain a failed build
    /// without making the user open the file.
    static func failureExcerpt(from log: String, limit: Int = 220) -> String {
        let lines = log.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let meaningful = lines.filter { line in
            !line.isEmpty
                && !line.hasPrefix("$ ")
                && !line.hasPrefix("> ")
                && !line.hasPrefix("vite v")
        }
        guard !meaningful.isEmpty else { return "" }
        let tail = meaningful.suffix(4).joined(separator: " · ")
        return String(tail.suffix(limit))
    }
}
