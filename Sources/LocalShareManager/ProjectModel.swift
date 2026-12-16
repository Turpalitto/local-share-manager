import Foundation
import AppKit
import SwiftUI
import CoreImage.CIFilterBuiltins
import Observation
import Darwin

struct Project: Identifiable, Codable, Equatable, Sendable {
    var id: String = UUID().uuidString.lowercased()
    var name: String
    var path: String
    var framework: String
    var packageManager: String
    var command: String
    var port: Int
    var favorite = false
    var autoStart = false
    /// Serve a production build instead of the dev server. A Vite dev server
    /// answers with dozens of unbundled modules and every module costs a full
    /// round trip through the tunnel.
    var production = false
    /// `quick` = Cloudflare Quick Tunnel (new trycloudflare.com URL per start),
    /// `custom` = named Cloudflare Tunnel with a stable hostname.
    var tunnelMode = TunnelMode.quick
    /// Public hostname for a named tunnel, e.g. `app.example.com`.
    var publicHostname = ""
    var recentAt = Date()

    enum CodingKeys: String, CodingKey { case id, name, path, framework, packageManager, command, port, favorite, autoStart, production, tunnelMode, publicHostname, recentAt }
}

extension Project {
    // Tolerant decoding: fields with defaults may be absent in older files,
    // while entries without required data throw and are skipped by ProjectStorage.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        name = try container.decode(String.self, forKey: .name)
        path = try container.decode(String.self, forKey: .path)
        framework = try container.decode(String.self, forKey: .framework)
        packageManager = try container.decode(String.self, forKey: .packageManager)
        command = try container.decode(String.self, forKey: .command)
        port = ProjectPortAllocator.clamped(try container.decode(Int.self, forKey: .port))
        favorite = try container.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        production = try container.decodeIfPresent(Bool.self, forKey: .production) ?? false
        tunnelMode = TunnelMode.normalized(try container.decodeIfPresent(String.self, forKey: .tunnelMode) ?? TunnelMode.quick)
        publicHostname = try container.decodeIfPresent(String.self, forKey: .publicHostname) ?? ""
        recentAt = try container.decodeIfPresent(Date.self, forKey: .recentAt) ?? Date()
    }

    var isCustomTunnel: Bool { TunnelMode.normalized(tunnelMode) == TunnelMode.custom }

    /// Stable HTTPS address of a named tunnel, or nil for Quick Tunnels.
    var customPublicURL: String? {
        guard isCustomTunnel, let host = TunnelPlanner.normalizeHostname(publicHostname) else { return nil }
        return "https://\(host)"
    }

    /// What the LaunchAgent actually runs. In production mode the dev command is
    /// replaced by the framework's preview server for the built bundle, so a
    /// KeepAlive relaunch cannot fall back to the dev server.
    var launchCommand: String {
        production && ProductionMode.supports(framework: framework)
            ? ProductionMode.serveCommand(framework: framework, packageManager: packageManager, port: port)
            : command
    }
}

enum ProjectStatus: Equatable {
    case stopped, starting, localOnly(Int), tunnelStarting(Int), online(Int, String), error(String)
}

extension ProjectStatus {
    var isError: Bool { if case .error = self { return true }; return false }
    var isOnline: Bool { if case .online = self { return true }; return false }
    var isTunnelStarting: Bool { if case .tunnelStarting = self { return true }; return false }
    var localPort: Int? {
        switch self {
        case .localOnly(let port), .tunnelStarting(let port): return port
        case .online(let port, _): return port
        default: return nil
        }
    }
}

/// Menu bar reflects the worst state instead of a fixed icon, so a dead
/// tunnel is visible while the window is closed.
enum MenuBarStatus {
    static func symbol(needsAttention: Bool, hasOnline: Bool) -> String {
        if needsAttention { return "exclamationmark.triangle.fill" }
        return hasOnline ? "network" : "network.slash"
    }
}

struct ProjectRuntime: Equatable {
    var status: ProjectStatus = .stopped
    var message: String?
    var verified = false
    var healthChecked = false

    var publicHealthFailed: Bool { status.isOnline && healthChecked && !verified }
    var needsAttention: Bool { status.isError || message != nil || publicHealthFailed }
}

enum LocalNetworkAccess {
    static func ipv4Address() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var matches: [(Int, String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let item = current.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let flags = UInt32(item.ifa_flags)
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_RUNNING) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var socketAddress = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard buffer.withUnsafeMutableBufferPointer({ inet_ntop(AF_INET, &socketAddress.sin_addr, $0.baseAddress, socklen_t(INET_ADDRSTRLEN)) }) != nil else { continue }
            let ip = String(cString: buffer)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { continue }
            let privateAddress = parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 100 && (64...127).contains(parts[1]))
            guard privateAddress else { continue }
            let rank = name == "en0" ? 0 : (Int(name.dropFirst(2)) ?? 20) + 1
            matches.append((rank, ip))
        }
        return matches.sorted { $0.0 < $1.0 }.first?.1
    }
}

struct Detection {
    var name: String
    var framework: String
    var packageManager: String
    var command: String
    var port: Int
}

enum ProjectDetector {
    static func detect(at url: URL) -> Detection {
        let name = url.lastPathComponent.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        let fm = FileManager.default
        let package = url.appendingPathComponent("package.json")
        if let data = try? Data(contentsOf: package),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = root["scripts"] as? [String: String] {
            let deps = (root["dependencies"] as? [String: Any] ?? [:]).merging(root["devDependencies"] as? [String: Any] ?? [:]) { a, _ in a }
            var framework = "Node.js"
            var port = 3000
            if deps["vite"] != nil || fm.fileExists(atPath: url.appendingPathComponent("vite.config.ts").path) || fm.fileExists(atPath: url.appendingPathComponent("vite.config.js").path) { framework = "Vite"; port = 5173 }
            else if deps["next"] != nil || fm.fileExists(atPath: url.appendingPathComponent("next.config.js").path) { framework = "Next.js"; port = 3000 }
            else if deps["astro"] != nil { framework = "Astro"; port = 4321 }
            else if deps["nuxt"] != nil { framework = "Nuxt"; port = 3000 }
            else if deps["svelte"] != nil || deps["@sveltejs/kit"] != nil { framework = "SvelteKit"; port = 5173 }
            else if deps["vue"] != nil { framework = "Vue"; port = 5173 }
            else if deps["react"] != nil { framework = "React"; port = 3000 }
            let pm: String
            if fm.fileExists(atPath: url.appendingPathComponent("pnpm-lock.yaml").path) { pm = "pnpm" }
            else if fm.fileExists(atPath: url.appendingPathComponent("yarn.lock").path) { pm = "yarn" }
            else if fm.fileExists(atPath: url.appendingPathComponent("bun.lock").path) || fm.fileExists(atPath: url.appendingPathComponent("bun.lockb").path) { pm = "bun" }
            else { pm = "npm" }
            let script = ["dev", "start", "serve"].first(where: { scripts[$0] != nil }) ?? scripts.keys.sorted().first ?? "dev"
            let args = framework == "Next.js" ? "--hostname 0.0.0.0" : "--host 0.0.0.0"
            let command: String
            if pm == "npm" { command = "npm run \(script) -- \(args)" }
            else if pm == "yarn" { command = "yarn \(script) \(args)" }
            else { command = "\(pm) run \(script) -- \(args)" }
            return Detection(name: name, framework: framework, packageManager: pm, command: command, port: port)
        }
        if fm.fileExists(atPath: url.appendingPathComponent("pubspec.yaml").path) {
            return Detection(name: name, framework: "Flutter Web", packageManager: "Flutter", command: "flutter run -d web-server --web-hostname 0.0.0.0 --web-port 5000", port: 5000)
        }
        if fm.fileExists(atPath: url.appendingPathComponent("manage.py").path) {
            return Detection(name: name, framework: "Django", packageManager: "Python", command: "python3 manage.py runserver 0.0.0.0:8000", port: 8000)
        }
        let pyproject = (try? String(contentsOf: url.appendingPathComponent("pyproject.toml"), encoding: .utf8)) ?? ""
        let requirements = (try? String(contentsOf: url.appendingPathComponent("requirements.txt"), encoding: .utf8)) ?? ""
        let pythonMeta = (pyproject + "\n" + requirements).lowercased()
        if pythonMeta.contains("fastapi") {
            return Detection(name: name, framework: "FastAPI", packageManager: "Python", command: "python3 -m uvicorn main:app --host 0.0.0.0 --port 8000", port: 8000)
        }
        if pythonMeta.contains("flask") {
            return Detection(name: name, framework: "Flask", packageManager: "Python", command: "python3 -m flask run --host 0.0.0.0 --port 5000", port: 5000)
        }
        if fm.fileExists(atPath: url.appendingPathComponent("pyproject.toml").path) || fm.fileExists(atPath: url.appendingPathComponent("requirements.txt").path) {
            return Detection(name: name, framework: "Python", packageManager: "Python", command: "python3 -m http.server 8000 --bind 0.0.0.0", port: 8000)
        }
        return Detection(name: name, framework: "Local website", packageManager: "Python", command: "python3 -m http.server 8000 --bind 0.0.0.0", port: 8000)
    }
}

enum LocalSharePaths {
    static let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/LocalShareManager", isDirectory: true)
    static let projectsFile = support.appendingPathComponent("projects.json")
    static let states = support.appendingPathComponent("state", isDirectory: true)
    static let logs = support.appendingPathComponent("logs", isDirectory: true)
    static let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    static let bundledHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LocalShareAgent").path
    static let helper = support.appendingPathComponent("bin/LocalShareAgent").path
    /// Resolved once: explicit override, bundled copy, `~/.local/bin`,
    /// Homebrew/MacPorts prefixes and `PATH`. Falls back to the historical
    /// location so "not installed" checks keep one stable path.
    static let cloudflared: String = {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cloudflared").path
        return CloudflaredLocator.locate(bundled: [bundled]) ?? CloudflaredLocator.defaultInstallPath
    }()

    /// Preserve ordinary path-safe IDs for compatibility. IDs requiring
    /// encoding use a reserved `x-<hex>` form; raw IDs in that form are also
    /// encoded so distinct IDs cannot collide and slashes cannot escape paths.
    static func projectComponent(_ id: String) -> String {
        let bytes = Array(id.utf8)
        let pathSafe = !bytes.isEmpty && bytes.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
        let suffix = bytes.dropFirst(min(2, bytes.count))
        let reservedEncoding = id.hasPrefix("x-") && suffix.count % 2 == 0 && suffix.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
        }
        if pathSafe && !reservedEncoding { return id }
        return "x-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func label(_ p: Project, _ role: String) -> String { "com.localshare.\(projectComponent(p.id)).\(role)" }
    static func plist(_ p: Project, _ role: String) -> URL { agents.appendingPathComponent(label(p, role) + ".plist") }
    static func log(_ p: Project, _ role: String) -> URL { logs.appendingPathComponent("\(projectComponent(p.id))-\(role).log") }
    static func childPID(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-server.pid") }
    static func urlFile(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-url.txt") }
    static func tunnelState(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-tunnel.json") }
    static func urlHistory(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-url-history.txt") }
    static func projectFiles(_ p: Project) -> [URL] {
        [
            plist(p, "server"), plist(p, "tunnel"), childPID(p),
            urlFile(p), tunnelState(p), urlHistory(p),            log(p, "server"), log(p, "tunnel"), log(p, "build"), log(p, "install"),
            log(p, "server").deletingPathExtension().appendingPathExtension("previous.log"),
            log(p, "tunnel").deletingPathExtension().appendingPathExtension("previous.log")
        ]
    }
}

struct LaunchService {
    static let domain = "gui/\(getuid())"
    static func output(_ args: [String]) -> (Int32, String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/launchctl"); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return (p.terminationStatus, String(decoding: data, as: UTF8.self)) }
        catch { return (127, error.localizedDescription) }
    }
    static func loaded(_ label: String) -> (Bool, String) { let r = output(["print", "\(domain)/\(label)"]); return (r.0 == 0, r.1) }
    static func pid(_ label: String) -> Int? {
        let r = loaded(label); guard r.0 else { return nil }
        return pid(in: r.1)
    }
    /// One `launchctl print` for both facts a refresh probe needs. `loaded`
    /// followed by a separate `pid` call launched launchctl twice for the same
    /// job — the tunnel label was queried that way every two seconds.
    static func job(_ label: String) -> (loaded: Bool, pid: Int?) {
        let r = loaded(label)
        return (r.0, r.0 ? pid(in: r.1) : nil)
    }
    private static func pid(in printOutput: String) -> Int? {
        printOutput.range(of: #"\bpid\s*=\s*(\d+)"#, options: .regularExpression).flatMap { match in
            let digits = printOutput[match].split(whereSeparator: { !$0.isNumber }).last.map(String.init) ?? ""
            return Int(digits)
        }
    }
    static func install(label: String, program: [String], runAtLoad: Bool, keepAlive: Bool, out: URL, err: URL, working: String? = nil, throttleInterval: Int? = nil) throws {
        try FileManager.default.createDirectory(at: LocalSharePaths.agents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let envPath = "\(home)/.local/bin:\(home)/.local/share/pnpm:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        var d: [String: Any] = ["Label": label, "ProgramArguments": program, "RunAtLoad": runAtLoad, "KeepAlive": keepAlive, "StandardOutPath": out.path, "StandardErrorPath": err.path, "ProcessType": "Background", "EnvironmentVariables": ["PATH": envPath, "HOME": home]]
        if let working { d["WorkingDirectory"] = working }
        if let throttleInterval { d["ThrottleInterval"] = throttleInterval }
        let url = LocalSharePaths.agents.appendingPathComponent(label + ".plist")
        let data = try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
        // A named-tunnel plist carries the Cloudflare token; keep it private
        // to the user instead of launchd's default world-readable file mode.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    static func bootstrap(label: String) throws {
        let pl = LocalSharePaths.agents.appendingPathComponent(label + ".plist")
        if loaded(label).0 {
            _ = output(["bootout", "\(domain)/\(label)"])
            // Wait for launchd to finish removing the job: bootstrapping while
            // the old instance is still going away returns EIO.
            for _ in 0..<12 {
                if !loaded(label).0 { break }
                usleep(100_000)
            }
        }
        var lastMessage = ""
        for attempt in 0..<BootstrapRetry.maxAttempts {
            let result = output(["bootstrap", domain, pl.path])
            if result.0 == 0 {
                _ = output(["kickstart", "\(domain)/\(label)"])
                return
            }
            lastMessage = result.1.trimmingCharacters(in: .whitespacesAndNewlines)
            guard BootstrapRetry.shouldRetry(status: result.0, output: lastMessage, attempt: attempt) else { break }
            usleep(BootstrapRetry.delayMicroseconds(attempt: attempt))
            if loaded(label).0 { _ = output(["bootout", "\(domain)/\(label)"]) }
        }
        let detail = lastMessage.isEmpty ? "launchctl bootstrap завершился с ошибкой" : lastMessage
        throw NSError(domain: "LocalShare", code: 5, userInfo: [NSLocalizedDescriptionKey: "Не удалось запустить фоновую задачу: \(detail)"])
    }
    static func stop(label: String) { if loaded(label).0 { _ = output(["bootout", "\(domain)/\(label)"]) } }
}

@MainActor @Observable final class ProjectStore {
    var projects: [Project] = []
    var runtime: [String: ProjectRuntime] = [:]
    var wifiReachable: [String: Bool] = [:]
    var notice: String?
    var error: String?
    var busy: Set<String> = []
    var keepAwake = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true
    var search = ""
    var shareWarningAccepted = UserDefaults.standard.bool(forKey: "shareWarningAccepted")
    var selectedQR: Project?
    var showStopAllConfirmation = false
    var pendingDependencies: Project?
    var pendingDependencyShare = false
    var showDependenciesPrompt = false
    var pendingShare: Project?
    var showShareConsent = false
    var pendingSensitivePort: (Project, Int)?
    var showSensitivePortWarning = false
    var pendingAutoStart: Project?
    private var approvedPorts: Set<String> = []
    private var publicCheckDates: [String: Date] = [:]
    private var externalPortCache: [String: (port: Int?, scannedAt: Date)] = [:]
    private var stopRequested: Set<String> = []
    private var refreshInProgress = false
    private var processProbeGeneration = 0
    private var awakeApplied: Bool?
    var tunnelManaged: [String: Bool] = [:]
    /// Cached in `refresh()`; `LocalNetworkAccess.ipv4Address()` runs a
    /// `getifaddrs` syscall and used to be called from a view getter on every
    /// body evaluation.
    var wifiAddress: String?
    /// Cached in `refresh()` so the card can warn before the first share.
    var cloudflaredInstalled = true
    private(set) var cooldownUntil: Date?
    private var tunnelURLs: [String: String] = [:]
    private var tunnelSnapshots: [String: TunnelSnapshot] = [:]
    private var publicChecks: [String: UUID] = [:]
    private let publicStatus: @MainActor (URL) async -> Int?
    private let monitor = ApplicationMonitor()
    private let tokenStore: TunnelTokenStoring
    private var tunnelTokenCache: [String: String] = [:]
    private var urlHistoryCache: [String: [String]] = [:]
    private var backgroundJobs: [String: DependencyInstallControl] = [:]
    /// Set by an explicit restart so the next start rebuilds even when the
    /// sources look unchanged (a manual "rebuild" must always rebuild).
    private var forceBuildOnce: Set<String> = []

    var menuBarSymbol: String {
        MenuBarStatus.symbol(
            needsAttention: runtime.values.contains(where: \.needsAttention),
            hasOnline: runtime.values.contains(where: { $0.status.isOnline })
        )
    }

    var cloudflareCooldownMessage: String? {
        guard CloudflareCooldown.isActive(until: cooldownUntil) else { return nil }
        let time = cooldownUntil?.formatted(date: .omitted, time: .standard) ?? ""
        return "Cloudflare: лимит запросов (429). Повтор после \(time)."
    }

    private var cooldownFile: URL { LocalSharePaths.states.appendingPathComponent("cloudflare-cooldown.json") }

    init(loadFromDisk: Bool = true, tokenStore: TunnelTokenStoring = FileTunnelTokenStore(), publicStatus: @escaping @MainActor (URL) async -> Int? = { await HTTPProbe.status(of: $0, timeout: 8) }) {
        self.publicStatus = publicStatus
        self.tokenStore = tokenStore
        if loadFromDisk {
            cooldownUntil = CloudflareCooldown.expiry(in: try? Data(contentsOf: LocalSharePaths.states.appendingPathComponent("cloudflare-cooldown.json")))
            load()
        }
    }

    /// Named-tunnel tokens live in the Keychain; the cache avoids a Keychain
    /// round trip on every refresh tick.
    func tunnelToken(for project: Project) -> String {
        if let cached = tunnelTokenCache[project.id] { return cached }
        let value = tokenStore.token(for: project.id) ?? ""
        tunnelTokenCache[project.id] = value
        return value
    }

    func setTunnelToken(_ token: String, for projectID: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        tokenStore.setToken(trimmed.isEmpty ? nil : trimmed, for: projectID)
        tunnelTokenCache[projectID] = trimmed
    }
    func load() {
        try? FileManager.default.createDirectory(at: LocalSharePaths.support, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: LocalSharePaths.states, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: LocalSharePaths.logs, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: LocalSharePaths.projectsFile), !data.isEmpty {
            if let values = try? JSONDecoder().decode([Project].self, from: data) {
                projects = values
            } else {
                projects = ProjectStorage.decodeProjects(from: data)
                let backup = LocalSharePaths.support.appendingPathComponent("projects.corrupt-\(Int(Date().timeIntervalSince1970)).json")
                try? data.write(to: backup)
                error = "Файл проектов повреждён. Восстановлено \(projects.count); резервная копия: \(backup.lastPathComponent)"
            }
        }
        // One-time reconciliation: rewrite installed LaunchAgent plists whose
        // stored program arguments drifted from current project settings
        // (the stale KeepAlive command that produced EADDRINUSE on port 5000).
        // Staggered so `launchctl` spawns do not delay the first window paint.
        Task { await reconcileAgents() }
        monitor.start { [weak self] in await self?.refresh() }
    }
    private func reconcileAgents() async {
        for project in projects {
            syncAgents(project)
            await Task.yield()
        }
    }
    func save() {
        do {
            let data = try JSONEncoder().encode(projects)
            try data.write(to: LocalSharePaths.projectsFile, options: .atomic)
        } catch {
            // Silently dropping this left the list unrecoverable on a full disk.
            self.error = "Не удалось сохранить список проектов: \(error.localizedDescription)"
        }
    }
    var visibleProjects: [Project] {
        let filtered = projects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        return filtered.sorted { if $0.favorite != $1.favorite { return $0.favorite }; return $0.recentAt > $1.recentAt }
    }
    func addProject(_ url: URL) {
        if projects.contains(where: { URL(fileURLWithPath: $0.path).standardizedFileURL == url.standardizedFileURL }) { notice = "Этот проект уже добавлен"; return }
        let d = ProjectDetector.detect(at: url)
        addProject(Project(name: d.name, path: url.path, framework: d.framework, packageManager: d.packageManager, command: d.command, port: d.port))
    }
    func addProject(_ project: Project) {
        guard ProjectPortAllocator.isValid(project.port) else { error = "Порт должен быть в диапазоне 1–65535."; return }
        if projects.contains(where: { URL(fileURLWithPath: $0.path).standardizedFileURL == URL(fileURLWithPath: project.path).standardizedFileURL }) { notice = "Этот проект уже добавлен"; return }
        processProbeGeneration += 1
        projects.append(project)
        save(); Task { await refresh() }
    }
    func edit(_ project: Project, syncAgents shouldSync: Bool = false) {
        guard ProjectPortAllocator.isValid(project.port) else { error = "Порт должен быть в диапазоне 1–65535."; return }
        if let i = projects.firstIndex(where: {$0.id == project.id}) {
            let previous = projects[i]
            if previous.path != project.path || previous.port != project.port || previous.command != project.command || previous.framework != project.framework || previous.packageManager != project.packageManager || previous.production != project.production {
                processProbeGeneration += 1
                externalPortCache.removeValue(forKey: project.id)
                publicCheckDates.removeValue(forKey: project.id)
                invalidateTunnelSnapshot(project)
            }
            projects[i] = project
            save()
        }
        if shouldSync { syncAgents(project) }
    }
    func remove(_ project: Project) async {
        await stop(project)
        for file in LocalSharePaths.projectFiles(project) { try? FileManager.default.removeItem(at: file) }
        projects.removeAll { $0.id == project.id }
        runtime.removeValue(forKey: project.id)
        wifiReachable.removeValue(forKey: project.id)
        tunnelManaged.removeValue(forKey: project.id)
        externalPortCache.removeValue(forKey: project.id)
        publicCheckDates.removeValue(forKey: project.id)
        tunnelURLs.removeValue(forKey: project.id)
        tunnelSnapshots.removeValue(forKey: project.id)
        urlHistoryCache.removeValue(forKey: project.id)
        approvedPorts = Set(approvedPorts.filter { !$0.hasPrefix("\(project.id):") })
        stopRequested.remove(project.id)
        setTunnelToken("", for: project.id)
        tunnelTokenCache.removeValue(forKey: project.id)
        DirectJobRegistry.shared.stop(LocalSharePaths.label(project, "server"))
        DirectJobRegistry.shared.stop(LocalSharePaths.label(project, "tunnel"))
        save()
    }
    func toggleFavorite(_ project: Project) { guard var p = projects.first(where: {$0.id == project.id}) else { return }; p.favorite.toggle(); edit(p) }
    func setAutostart(_ project: Project, _ value: Bool) {
        guard var p = projects.first(where: {$0.id == project.id}) else { return }
        p.autoStart = value; edit(p)
        syncAgents(p)
        notice = value ? "Будет запускаться при входе в Mac" : "Автозапуск отключён"
    }
    /// Re-syncs installed LaunchAgent plists after project settings changed so
    /// a later autostart/KeepAlive relaunch cannot run a stale command or point
    /// the tunnel at the wrong port (the EADDRINUSE-on-5000 regression). When
    /// the installed program arguments actually differ and the job is loaded,
    /// the job is reloaded so the change takes effect immediately.
    ///
    /// The `launchctl` work is detached: it used to block the window on every
    /// settings save and on app launch (four to six process spawns per project).
    func syncAgents(_ p: Project) {
        guard let stored = projects.first(where: { $0.id == p.id }) else { return }
        processProbeGeneration += 1
        let server = [LocalSharePaths.helper, stored.path, stored.launchCommand, LocalSharePaths.childPID(stored).path]
        let token = stored.isCustomTunnel ? tunnelToken(for: stored) : nil
        let tunnel = TunnelPlanner.plan(project: stored, port: stored.port, cloudflared: LocalSharePaths.cloudflared, token: token).program
        Task.detached(priority: .utility) {
            Self.syncAgent(stored, role: "server", program: server)
            Self.syncAgent(stored, role: "tunnel", program: tunnel)
        }
    }
    private nonisolated static func syncAgent(_ p: Project, role: String, program: [String]) {
        let lbl = LocalSharePaths.label(p, role)
        let loaded = LaunchService.loaded(lbl).0
        guard loaded || FileManager.default.fileExists(atPath: LocalSharePaths.plist(p, role).path) else { return }
        let argumentsChanged = installedProgram(p, role: role).map { $0 != program } ?? true
        try? LaunchService.install(label: lbl, program: program, runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, role), err: LocalSharePaths.log(p, role), throttleInterval: role == "tunnel" ? 3600 : nil)
        if loaded && argumentsChanged {
            // launchd keeps the job definition in memory: a rewritten plist is
            // only picked up by a full reload (kickstart -k would reuse the
            // stale definition). bootstrap() does bootout + bootstrap.
            try? LaunchService.bootstrap(label: lbl)
        }
    }
    private nonisolated static func installedProgram(_ p: Project, role: String) -> [String]? {
        guard let data = try? Data(contentsOf: LocalSharePaths.plist(p, role)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["ProgramArguments"] as? [String]
    }
    private func refreshInput(for project: Project, now: Date) -> ProjectRefreshInput {
        let cached = externalPortCache[project.id]
        let cacheIsFresh = cached.map { now.timeIntervalSince($0.scannedAt) < 8 } ?? false
        return ProjectRefreshInput(
            generation: processProbeGeneration,
            projectID: project.id,
            projectPath: project.path,
            projectCommand: project.launchCommand,
            preferredPort: project.port,
            serverLabel: LocalSharePaths.label(project, "server"),
            tunnelLabel: LocalSharePaths.label(project, "tunnel"),
            childPIDPath: LocalSharePaths.childPID(project).path,
            tunnelLogPath: LocalSharePaths.log(project, "tunnel").path,
            serverLogPath: LocalSharePaths.log(project, "server").path,
            cloudflaredPath: LocalSharePaths.cloudflared,
            cachedExternalPort: cacheIsFresh ? cached?.port : nil,
            externalCacheIsFresh: cacheIsFresh,
            tunnelStatePath: LocalSharePaths.tunnelState(project).path,
            tunnelSnapshot: tunnelSnapshots[project.id],
            directServerPID: DirectJobRegistry.shared.pid(for: LocalSharePaths.label(project, "server")),
            directTunnelPID: DirectJobRegistry.shared.pid(for: LocalSharePaths.label(project, "tunnel"))
        )
    }

    private func updateExternalPortCache(from observation: ProjectRefreshObservation) {
        guard observation.generation == processProbeGeneration,
              observation.didScanExternalPort,
              let current = projects.first(where: { $0.id == observation.projectID }),
              current.path == observation.projectPath,
              current.command == observation.projectCommand,
              current.port == observation.preferredPort else { return }
        externalPortCache[current.id] = (observation.externalPort, Date())
    }

    private func processObservation(for project: Project) async -> ProjectRefreshObservation {
        let input = refreshInput(for: project, now: Date())
        let observation = await Task.detached(priority: .utility) {
            ProjectProcessInspector.observe(input)
        }.value
        updateExternalPortCache(from: observation)
        if observation.generation == processProbeGeneration,
           let current = projects.first(where: { $0.id == project.id }),
           current.path == observation.projectPath, current.launchCommand == observation.projectCommand,
           current.port == observation.preferredPort {
            acceptTunnelSnapshot(observation.tunnelSnapshot, for: current)
            if let seconds = observation.retryAfterSeconds { recordCooldown(seconds: seconds) }
        }
        return observation
    }

    func refresh() async {
        guard !refreshInProgress else { return }
        refreshInProgress = true
        defer { refreshInProgress = false }

        let generation = processProbeGeneration
        let now = Date()
        let inputs = projects.map { refreshInput(for: $0, now: now) }
        let observations = await ProjectProcessInspector.observeAll(inputs)
        guard generation == processProbeGeneration else { return }

        for observation in observations {
            guard let p = projects.first(where: { $0.id == observation.projectID }),
                  p.path == observation.projectPath,
                  p.launchCommand == observation.projectCommand,
                  p.port == observation.preferredPort else { continue }
            updateExternalPortCache(from: observation)
            acceptTunnelSnapshot(observation.tunnelSnapshot, for: p)
            tunnelManaged[p.id] = observation.tunnelLoaded
            if let address = observation.wifiAddress { wifiAddress = address }
            cloudflaredInstalled = observation.cloudflaredInstalled
            if let seconds = observation.retryAfterSeconds {
                recordCooldown(seconds: seconds)
            }
            if observation.projectMissing {
                runtime[p.id] = ProjectRuntime(status: .error("Папка проекта не найдена"))
                continue
            }

            if let port = observation.listeningPort {
                wifiReachable[p.id] = observation.wifiReachable ?? false
                // A named tunnel has no trycloudflare.com line in its log; its
                // address is the hostname configured in the project.
                let tunnelHealth: TunnelHealth = {
                    if p.isCustomTunnel, let stable = p.customPublicURL,
                       observation.tunnelLoaded || observation.tunnelPID != nil {
                        return .ready(stable)
                    }
                    return observation.tunnelHealth
                }()
                switch tunnelHealth {
                case .ready(let url):
                    persistTunnelURL(url, for: p)
                    let old = runtime[p.id]
                    let isSameURL: Bool = { if case .online(_, let previous) = old?.status { return previous == url }; return false }()
                    let checked = isSameURL ? (old?.healthChecked ?? false) : false
                    runtime[p.id] = ProjectRuntime(status: .online(port, url), message: isSameURL ? old?.message : nil, verified: isSameURL && (old?.verified ?? false), healthChecked: checked)
                    if Date().timeIntervalSince(publicCheckDates[p.id] ?? .distantPast) >= 15 {
                        publicCheckDates[p.id] = Date()
                        Task { await verifyPublic(url, project: p) }
                    }
                case .starting:
                    runtime[p.id] = ProjectRuntime(status: .tunnelStarting(port))
                case .failed(let message), .dead(let message):
                    // A live pid with a terminal tunnel error used to look
                    // online; the public link was already dead.
                    runtime[p.id] = ProjectRuntime(status: .localOnly(port), message: message)
                case .inactive:
                    runtime[p.id] = ProjectRuntime(status: .localOnly(port))
                }
            } else if observation.serverPID != nil || busy.contains(p.id) {
                runtime[p.id] = ProjectRuntime(status: .starting)
            } else if observation.tunnelPID != nil {
                runtime[p.id] = ProjectRuntime(status: .error("Туннель запущен, локальный сервер не отвечает"))
            } else {
                runtime[p.id] = ProjectRuntime(status: .stopped)
                wifiReachable.removeValue(forKey: p.id)
            }
        }
        await updateAwake()
    }
    private func persistTunnelURL(_ url: String, for p: Project) {
        guard tunnelURLs[p.id] != url else { return }
        tunnelURLs[p.id] = url
        try? (url + "\n").write(to: LocalSharePaths.urlFile(p), atomically: true, encoding: .utf8)
    }
    private func acceptTunnelSnapshot(_ snapshot: TunnelSnapshot?, for p: Project) {
        guard tunnelSnapshots[p.id] != snapshot else { return }
        if tunnelSnapshots[p.id]?.process != snapshot?.process {
            publicCheckDates.removeValue(forKey: p.id)
            publicChecks.removeValue(forKey: p.id)
            if runtime[p.id]?.status.isOnline == true {
                runtime[p.id]?.verified = false
                runtime[p.id]?.healthChecked = false
                runtime[p.id]?.message = nil
            }
        }
        tunnelSnapshots[p.id] = snapshot
        if let snapshot, let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: LocalSharePaths.tunnelState(p), options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: LocalSharePaths.tunnelState(p))
        }
    }
    private func invalidateTunnelSnapshot(_ p: Project) {
        tunnelSnapshots.removeValue(forKey: p.id)
        publicCheckDates.removeValue(forKey: p.id)
        publicChecks.removeValue(forKey: p.id)
        try? FileManager.default.removeItem(at: LocalSharePaths.tunnelState(p))
    }
    private func recordCooldown(seconds: Int) {
        let until = Date().addingTimeInterval(TimeInterval(max(seconds, 30)))
        guard until > (cooldownUntil ?? .distantPast) else { return }
        cooldownUntil = until
        try? FileManager.default.createDirectory(at: LocalSharePaths.states, withIntermediateDirectories: true)
        if let data = CloudflareCooldown.payload(until: until) { try? data.write(to: cooldownFile, options: .atomic) }
    }
    func wifiURL(_ port: Int) -> String? { wifiAddress.map { "http://\($0):\(port)" } }
    func copyWiFiLink(_ port: Int) {
        guard let value = wifiURL(port) else { notice = "Не удалось определить адрес Wi-Fi сети"; return }
        copyToClipboard(value, success: "Ссылка Wi-Fi скопирована")
    }
    func copyWiFiLink(_ value: String) {
        guard URL(string: value)?.scheme == "http" else { notice = "Ссылка Wi-Fi некорректна"; return }
        copyToClipboard(value, success: "Ссылка Wi-Fi скопирована")
    }
    func start(_ project: Project, share: Bool) {
        guard !busy.contains(project.id) else { return }
        guard FileManager.default.fileExists(atPath: project.path) else { error = "Папка проекта не найдена. Откройте ••• → «Найти папку…»."; return }
        if share && !shareWarningAccepted { requestShare(project); return }
        if ["npm", "pnpm", "yarn", "bun"].contains(project.packageManager), !FileManager.default.fileExists(atPath: URL(fileURLWithPath: project.path).appendingPathComponent("node_modules").path) {
            pendingDependencies = project; pendingDependencyShare = share; showDependenciesPrompt = true
            NSApp.activate(ignoringOtherApps: true); NSApp.windows.first?.makeKeyAndOrderFront(nil)
            return
        }
        processProbeGeneration += 1
        busy.insert(project.id)
        stopRequested.remove(project.id)
        Task {
            do {
                var p = project; p.recentAt = Date(); edit(p)
                var port = await currentPort(project: p)
                if aborted(p) { busy.remove(project.id); await refresh(); return }
                // A running server is not proof of a fresh bundle: after an
                // edit the published build would silently stay one version
                // behind, so a stale bundle forces a rebuild and a restart.
                if port != nil, p.production, ProductionMode.supports(framework: p.framework) {
                    let root = URL(fileURLWithPath: p.path, isDirectory: true)
                    let plan = ProductionMode.plan(framework: p.framework, packageManager: p.packageManager, port: p.port, projectRoot: root)
                    let stale = await Task.detached(priority: .userInitiated) {
                        plan.map { ProductionMode.needsBuild(projectRoot: root, plan: $0) } ?? false
                    }.value
                    if stale || forceBuildOnce.contains(p.id) {
                        await stopServerForRebuild(p)
                        port = nil
                    }
                }
                if aborted(p) { busy.remove(project.id); await refresh(); return }
                if port == nil {
                    let serverLabel = LocalSharePaths.label(p, "server")
                    var inUse = await listeningPortsInUse()
                    if aborted(p) { busy.remove(project.id); await refresh(); return }
                    guard let firstPort = availablePort(startingAt: p.port, inUse: inUse) else {
                        throw NSError(domain: "LocalShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не нашёл свободный порт рядом с \(p.port). Укажите порт в настройках проекта."])
                    }
                    let firstCommand = ProjectPortCommand.applying(port: firstPort, to: p.command, framework: p.framework, packageManager: p.packageManager)
                    if firstPort != p.port || firstCommand != p.command {
                        await stopJob(serverLabel)
                        p.port = firstPort
                        p.command = firstCommand
                        edit(p)
                    } else if await occupiedPortInServerLog(p) != nil {
                        // A stale KeepAlive service may still be queued after a failed start.
                        await stopJob(serverLabel)
                    }

                    var retryCount = 0
                    if await buildProductionIfNeeded(p) { busy.remove(project.id); await refresh(); return }
                    try await startServer(p)
                    while port == nil {
                        var conflictPort: Int?
                        for _ in 0..<40 {
                            try await Task.sleep(for: .milliseconds(500))
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            port = await currentPort(project: p)
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            if port != nil { break }
                            if let failedPort = await occupiedPortInServerLog(p) { conflictPort = failedPort; break }
                            if await jobPID(serverLabel) == nil { break }
                        }
                        guard port == nil, let failedPort = conflictPort else { break }
                        await stopJob(serverLabel)
                        retryCount += 1
                        guard retryCount <= 5 else {
                            throw NSError(domain: "LocalShare", code: Int(EADDRINUSE), userInfo: [NSLocalizedDescriptionKey: "Не удалось подобрать рабочий порт после пяти попыток. Проверьте команду запуска проекта."])
                        }
                        inUse = await listeningPortsInUse()
                        if aborted(p) { busy.remove(project.id); await refresh(); return }
                        let nextPort = max(p.port + 1, failedPort + 1)
                        guard let replacementPort = availablePort(startingAt: nextPort, inUse: inUse) else {
                            throw NSError(domain: "LocalShare", code: Int(EADDRINUSE), userInfo: [NSLocalizedDescriptionKey: "Порт \(failedPort) занят, и рядом нет свободного порта. Измените диапазон портов проекта в настройках."])
                        }
                        p.port = replacementPort
                        p.command = ProjectPortCommand.applying(port: replacementPort, to: p.command, framework: p.framework, packageManager: p.packageManager)
                        edit(p)
                        port = nil
                        try await startServer(p)
                    }
                }
                guard let localPort = port else {
                    let serverLabel = LocalSharePaths.label(p, "server")
                    if let occupiedPort = await occupiedPortInServerLog(p) {
                        await stopJob(serverLabel)
                        throw NSError(domain: "LocalShare", code: Int(EADDRINUSE), userInfo: [NSLocalizedDescriptionKey: "Порт \(occupiedPort) занят. Менеджер остановил повторные запуски, чтобы не оставлять фоновый процесс в цикле."])
                    }
                    // KeepAlive would otherwise relaunch a command that failed
                    // to start indefinitely, potentially growing its log forever.
                    await stopJob(serverLabel)
                    let excerpt = String(LogParser.redact(lastLog(p, "server")).suffix(220))
                    throw NSError(domain: "LocalShare", code: 1, userInfo: [NSLocalizedDescriptionKey: excerpt.isEmpty ? "Сервер не запустился. Проверьте команду проекта в настройках." : "Сервер не запустился: " + excerpt])
                }
                if p.port != localPort { p.port = localPort; edit(p) }
                let localHTTPReady = await localHTTPResponds(localPort)
                if aborted(p) { busy.remove(project.id); await refresh(); return }
                guard localHTTPReady else { throw NSError(domain: "LocalShare", code: 11, userInfo: [NSLocalizedDescriptionKey: "Локальный сервер открыл порт, но пока не отвечает на HTTP-запросы."]) }
                if share {
                    if Self.sensitivePorts.contains(localPort), !approvedPorts.contains("\(p.id):\(localPort)") {
                        pendingSensitivePort = (p, localPort); showSensitivePortWarning = true; busy.remove(project.id); return
                    }
                    if pendingAutoStart?.id == p.id { pendingAutoStart = nil; setAutostart(p, true); p = projects.first(where: { $0.id == p.id }) ?? p }
                    let token = tunnelToken(for: p)
                    if let validation = TunnelPlanner.validationError(project: p, token: token) {
                        throw NSError(domain: "LocalShare", code: 2, userInfo: [NSLocalizedDescriptionKey: validation])
                    }
                    if !FileManager.default.fileExists(atPath: LocalSharePaths.cloudflared) {
                        throw NSError(domain: "LocalShare", code: 2, userInfo: [NSLocalizedDescriptionKey: "cloudflared не найден. Установите: brew install cloudflared (или положите бинарь в ~/.local/bin)."])
                    }
                    try await startTunnel(p, port: localPort)
                    var found: String?
                    if p.isCustomTunnel, let stable = p.customPublicURL {
                        // The hostname is known in advance; wait briefly for the
                        // process to appear, then let HTTP checks verify it.
                        for _ in 0..<20 {
                            try await Task.sleep(for: .milliseconds(500))
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            if await jobPID(LocalSharePaths.label(p, "tunnel")) != nil { found = stable; break }
                        }
                    } else {
                        for _ in 0..<60 {
                            try await Task.sleep(for: .milliseconds(500))
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            found = await tunnelURLFromLog(p); if found != nil { break }; if await jobPID(LocalSharePaths.label(p, "tunnel")) == nil { break }
                        }
                    }
                    guard let url = found else {
                        await stopJob(LocalSharePaths.label(p, "tunnel"))
                        let excerpt = String(LogParser.redact(lastLog(p, "tunnel")).suffix(250))
                        throw NSError(domain: "LocalShare", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cloudflare не выдал ссылку. Автоповтор остановлен, чтобы не увеличивать ограничение запросов. Локальный проект продолжает работать.\n" + excerpt])
                    }
                    copyToClipboard(url, success: "Публичная ссылка скопирована")
                    try? await Task.sleep(for: .milliseconds(350))
                    if aborted(p) { busy.remove(project.id); await refresh(); return }
                    selectedQR = p
                }
                await refresh()
            } catch { self.error = LogParser.redact(error.localizedDescription) }
            busy.remove(project.id); await refresh()
        }
    }
    private func aborted(_ p: Project) -> Bool {
        // A stop, removal, relocation, or configuration change while an off-main
        // probe is running must win over the stale result and KeepAlive retries.
        guard let current = projects.first(where: { $0.id == p.id }),
              current.path == p.path,
              current.command == p.command,
              current.framework == p.framework,
              current.packageManager == p.packageManager,
              current.production == p.production,
              current.port == p.port else {
            stopRequested.remove(p.id)
            return true
        }
        guard stopRequested.contains(p.id) else { return false }
        stopRequested.remove(p.id)
        return true
    }
    private func currentPort(project: Project) async -> Int? {
        let observation = await processObservation(for: project)
        return observation.listeningPort
    }
    private func occupiedPortInServerLog(_ project: Project) async -> Int? {
        // Reading up to 128 KB of log is I/O; the retry loop calls this every
        // half second, so it runs off the main actor.
        let path = LocalSharePaths.log(project, "server")
        let log = await Task.detached(priority: .userInitiated) { readTail(of: path) }.value
        // Conflict without a port in the message (Python's Errno 48): assume
        // the configured port — that is the one we asked the server to bind.
        return LogParser.occupiedPort(in: log) ?? (LogParser.hasAddressConflict(log) ? project.port : nil)
    }
    /// `launchctl` is synchronous and can spend seconds inside `bootstrap`'s
    /// retry loop; start paths call these instead of blocking the main actor.
    private func stopJob(_ label: String) async {
        await Task.detached(priority: .userInitiated) {
            LaunchService.stop(label: label)
            DirectJobRegistry.shared.stop(label)
        }.value
    }
    private func jobPID(_ label: String) async -> Int? {
        if let pid = DirectJobRegistry.shared.pid(for: label) { return pid }
        return await Task.detached(priority: .userInitiated) { LaunchService.pid(label) }.value
    }
    private func listeningPortsInUse() async -> Set<Int> {
        await Task.detached(priority: .utility) {
            ProjectProcessInspector.listeningPortsInUse()
        }.value
    }
    private func availablePort(startingAt preferred: Int, inUse: Set<Int>) -> Int? {
        ProjectPortAllocator.firstAvailable(preferred: preferred, inUse: inUse)
    }
    private func localHTTPResponds(_ port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)") else { return false }
        let status = await HTTPProbe.status(of: url, timeout: 3)
        return status.map { (200..<500).contains($0) } ?? false
    }
    /// Rebuilds the bundle before a production start. Returns true when the
    /// start must stop (the user cancelled, or the build failed).
    private func buildProductionIfNeeded(_ p: Project) async -> Bool {
        guard p.production, ProductionMode.supports(framework: p.framework) else { return false }
        let forced = forceBuildOnce.remove(p.id) != nil
        let root = URL(fileURLWithPath: p.path, isDirectory: true)
        let plan = ProductionMode.plan(framework: p.framework, packageManager: p.packageManager, port: p.port, projectRoot: root)
        let stale = await Task.detached(priority: .userInitiated) {
            plan.map { ProductionMode.needsBuild(projectRoot: root, plan: $0) } ?? false
        }.value
        // A restart with unchanged sources should not pay for a rebuild.
        guard forced || stale else { return false }
        runtime[p.id] = ProjectRuntime(status: .starting, message: "Собираем production-сборку…")
        let control = DependencyInstallControl()
        backgroundJobs[p.id] = control
        let result = await ProductionBuilder.run(
            command: plan?.buildCommand ?? ProductionMode.buildCommand(packageManager: p.packageManager),
            projectPath: p.path,
            logPath: LocalSharePaths.log(p, "build").path,
            home: FileManager.default.homeDirectoryForCurrentUser.path,
            control: control
        )
        backgroundJobs.removeValue(forKey: p.id)
        runtime[p.id] = ProjectRuntime(status: .starting)
        if result.cancelled || aborted(p) { return true }
        guard result.exitCode == 0 else {
            let excerpt = ProductionBuilder.failureExcerpt(
                from: readTail(of: LocalSharePaths.log(p, "build"), maxBytes: 32_768)
            )
            error = excerpt.isEmpty
                ? "Сборка не удалась. Откройте логи проекта → «Сборка»."
                : "Сборка не удалась: \(excerpt)"
            return true
        }
        return false
    }
    /// Installing the helper, rewriting the plist and running `launchctl` all
    /// block — `bootstrap` alone can spend seconds in its retry loop — so they
    /// run detached instead of freezing the window while a server starts.
    private func startServer(_ p: Project) async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.installServerJob(p)
            }.value
        } catch {
            // launchd unavailable (sandboxed environment, restricted machine):
            // supervise the project directly so local and public sharing still work.
            let logURL = LocalSharePaths.log(p, "server")
            try await Task.detached(priority: .userInitiated) {
                try Self.installHelper()
                _ = try DirectJobLauncher.launchServer(project: p, helper: LocalSharePaths.helper, logURL: logURL, home: home)
            }.value
            notice = "Проект запущен без launchd (резервный режим)"
        }
    }
    private nonisolated static func installServerJob(_ p: Project) throws {
        try installHelper()
        try FileManager.default.createDirectory(at: LocalSharePaths.states, withIntermediateDirectories: true)
        let label = LocalSharePaths.label(p, "server")
        let loaded = LaunchService.loaded(label).0
        if !loaded { try? Data().write(to: LocalSharePaths.log(p, "server"), options: .atomic) }
        let program = [LocalSharePaths.helper, p.path, p.launchCommand, LocalSharePaths.childPID(p).path]
        let argumentsChanged = installedProgram(p, role: "server").map { $0 != program } ?? true
        try LaunchService.install(label: label, program: program, runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, "server"), err: LocalSharePaths.log(p, "server"))
        if loaded && argumentsChanged {
            // A loaded job still runs its old in-memory definition (the stale
            // KeepAlive command that caused EADDRINUSE). Force a clean reload.
            _ = LaunchService.output(["bootout", "\(LaunchService.domain)/\(label)"])
        }
        try bootstrapIfNeeded(p, role: "server")
    }
    private nonisolated static func installHelper() throws {
        let source = URL(fileURLWithPath: LocalSharePaths.bundledHelper)
        let target = URL(fileURLWithPath: LocalSharePaths.helper)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let srcDate = (try? FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date) ?? .distantPast
        let dstDate = (try? FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate] as? Date) ?? .distantPast
        guard !FileManager.default.fileExists(atPath: target.path) || srcDate > dstDate else { return }
        let temp = target.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: temp)
        try FileManager.default.copyItem(at: source, to: temp)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temp.path)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: temp, to: target)
    }
    private func startTunnel(_ p: Project, port: Int) async throws {
        let label = LocalSharePaths.label(p, "tunnel")
        if let message = cloudflareCooldownMessage {
            throw NSError(domain: "LocalShare", code: 429, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let token = tunnelToken(for: p)
        if let validation = TunnelPlanner.validationError(project: p, token: token) {
            throw NSError(domain: "LocalShare", code: 2, userInfo: [NSLocalizedDescriptionKey: validation])
        }
        let plan = TunnelPlanner.plan(project: p, port: port, cloudflared: LocalSharePaths.cloudflared, token: token)
        if await jobPID(label) != nil {
            // A live pid is not a working tunnel: after Cloudflare reaps the
            // ephemeral tunnel, cloudflared retries "Tunnel not found" forever
            // and the old link stays dead. Recreate instead of returning.
            let health = await processObservation(for: p).tunnelHealth
            if aborted(p) { throw CancellationError() }
            let effective: TunnelHealth = (p.isCustomTunnel ? plan.stablePublicURL.map { .ready($0) } : nil) ?? health
            switch effective {
            case .ready, .starting: return
            case .inactive, .failed, .dead: await stopJob(label)
            }
        }
        // Quick Tunnel URLs die on restart, so keep the old one in history.
        // A named tunnel keeps its hostname; nothing expires.
        if plan.requiresProvisionedURL,
           let old = tunnelURLs[p.id] ?? (try? String(contentsOf: LocalSharePaths.urlFile(p), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !old.isEmpty {
            let history = LocalSharePaths.urlHistory(p)
            let previous = (try? String(contentsOf: history, encoding: .utf8)) ?? ""
            let lines = (previous + "\(Date().formatted()) Expired  \(old)\n").split(separator: "\n").suffix(5)
            try? lines.joined(separator: "\n").appending("\n").write(to: history, atomically: true, encoding: .utf8)
            urlHistoryCache.removeValue(forKey: p.id)
        }
        tunnelURLs.removeValue(forKey: p.id)
        processProbeGeneration += 1
        invalidateTunnelSnapshot(p)
        try? FileManager.default.removeItem(at: LocalSharePaths.urlFile(p))
        let logURL = LocalSharePaths.log(p, "tunnel")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // The plist write, the 512 KB log archive and `launchctl` all block;
        // none of them belong on the main actor.
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: LocalSharePaths.logs, withIntermediateDirectories: true)
                // Keep the tail of the failed attempt: wiping the log before the start
                // left nothing to diagnose when cloudflared never ran.
                LogRetention.archiveBeforeRestart(logURL)
                try LaunchService.install(label: label, program: plan.program, runAtLoad: p.autoStart, keepAlive: true, out: logURL, err: logURL, throttleInterval: 3600)
                // bootstrap() already boots out a loaded job, so a restart always picks
                // up the plist written above (kickstart would reuse stale arguments).
                try LaunchService.bootstrap(label: label)
            }.value
        } catch {
            // Fall back to supervising cloudflared directly instead of failing
            // the share outright when launchd refuses the job.
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: LocalSharePaths.logs, withIntermediateDirectories: true)
                _ = try DirectJobLauncher.launchTunnel(plan: plan, label: label, logURL: logURL, home: home)
            }.value
            notice = "Туннель запущен без launchd (резервный режим)"
        }
        processProbeGeneration += 1
    }
    private nonisolated static func bootstrapIfNeeded(_ p: Project, role: String) throws {
        let label = LocalSharePaths.label(p, role)
        if LaunchService.loaded(label).0 { return }
        try LaunchService.bootstrap(label: label)
    }
    /// UI state is updated immediately; the two `launchctl bootout` calls run
    /// off the main actor, so stopping several projects cannot freeze the window.
    func stop(_ p: Project) async {
        processProbeGeneration += 1
        stopRequested.insert(p.id)
        backgroundJobs.removeValue(forKey: p.id)?.cancel()
        externalPortCache.removeValue(forKey: p.id)
        try? FileManager.default.removeItem(at: LocalSharePaths.childPID(p))
        try? FileManager.default.removeItem(at: LocalSharePaths.urlFile(p))
        tunnelURLs.removeValue(forKey: p.id)
        invalidateTunnelSnapshot(p)
        runtime[p.id] = ProjectRuntime(status: .stopped)
        notice = "\(p.name): остановлено"
        let labels = [LocalSharePaths.label(p, "tunnel"), LocalSharePaths.label(p, "server")]
        await Task.detached(priority: .userInitiated) {
            for label in labels {
                LaunchService.stop(label: label)
                DirectJobRegistry.shared.stop(label)
            }
        }.value
        await updateAwake()
    }
    func stopTunnel(_ p: Project) async {
        processProbeGeneration += 1
        let label = LocalSharePaths.label(p, "tunnel")
        try? FileManager.default.removeItem(at: LocalSharePaths.urlFile(p))
        tunnelURLs.removeValue(forKey: p.id)
        invalidateTunnelSnapshot(p)
        let port = runtime[p.id]?.status.localPort
        runtime[p.id] = ProjectRuntime(status: port.map { ProjectStatus.localOnly($0) } ?? .stopped, message: port == nil ? nil : "Туннель остановлен; локальный проект продолжает работать.")
        notice = "Туннель для «\(p.name)» остановлен"
        await Task.detached(priority: .userInitiated) {
            LaunchService.stop(label: label)
            DirectJobRegistry.shared.stop(label)
        }.value
        await updateAwake()
    }
    func stopAll() async { for p in projects { await stop(p) } }
    /// Explicit restart: always rebuilds a production bundle, even when the
    /// sources look unchanged.
    func restart(_ project: Project, share: Bool) {
        forceBuildOnce.insert(project.id)
        Task {
            await stop(project)
            start(project, share: share)
        }
    }
    /// Boots the server out and waits for its port to close so the rebuild can
    /// bind the same port again.
    private func stopServerForRebuild(_ p: Project) async {
        let label = LocalSharePaths.label(p, "server")
        await Task.detached(priority: .userInitiated) {
            LaunchService.stop(label: label)
        }.value
        for _ in 0..<20 {
            if await currentPort(project: p) == nil { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
    func url(_ p: Project) -> String? {
        // SwiftUI calls this from MenuBarView while rendering. Keep it purely
        // in-memory; launchctl is synchronous and must never run in a view getter.
        guard let state = runtime[p.id], case .online(_, let value) = state.status else { return nil }
        return value
    }
    func showLogs(_ p: Project) { NSWorkspace.shared.activateFileViewerSelecting([LocalSharePaths.log(p, "server"), LocalSharePaths.log(p, "tunnel"), LocalSharePaths.log(p, "build"), LocalSharePaths.log(p, "install")]) }
    /// The log sheet reads once per selection instead of twice per render.
    func logTextAsync(_ p: Project, _ role: String) async -> String {
        let path = LocalSharePaths.log(p, role).path
        return await Task.detached(priority: .userInitiated) {
            let text = readTail(of: URL(fileURLWithPath: path), maxBytes: 131_072)
            let recent = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(500).joined(separator: "\n")
            return LogParser.redact(recent)
        }.value
    }
    /// Redacted copy of both logs for a bug report. Raw files are never
    /// exported: they can contain tokens printed by the project's own server.
    func redactedLogExport(_ p: Project) async -> String {
        let server = LocalSharePaths.log(p, "server").path
        let tunnel = LocalSharePaths.log(p, "tunnel").path
        let build = LocalSharePaths.log(p, "build").path
        let install = LocalSharePaths.log(p, "install").path
        let name = p.name
        return await Task.detached(priority: .userInitiated) {
            var parts = ["# \(name)", "# \(Date().formatted())", ""]
            for (role, path) in [("server", server), ("tunnel", tunnel), ("build", build), ("install", install)] {
                parts.append("## \(role)")
                parts.append(LogParser.redact(readTail(of: URL(fileURLWithPath: path), maxBytes: 131_072)))
                parts.append("")
            }
            return parts.joined(separator: "\n")
        }.value
    }
    /// Previous public links, newest first. Quick Tunnel URLs die on restart.
    /// Cached: the card menu is rebuilt on every refresh tick.
    func urlHistory(_ p: Project) -> [String] {
        if let cached = urlHistoryCache[p.id] { return cached }
        let text = (try? String(contentsOf: LocalSharePaths.urlHistory(p), encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n").reversed().map(String.init)
        urlHistoryCache[p.id] = lines
        return lines
    }
    func clearLogs(_ p: Project) {
        processProbeGeneration += 1
        var cleared = true
        for role in ["server", "tunnel", "build", "install"] {
            if !truncateFileInPlace(LocalSharePaths.log(p, role)) { cleared = false }
        }
        if var snapshot = tunnelSnapshots[p.id] {
            snapshot.offset = 0
            snapshot.partialLine = ""
            acceptTunnelSnapshot(snapshot, for: p)
        }
        if cleared { notice = "Логи очищены" }
        else { error = "Не удалось очистить логи" }
    }
    private func lastLog(_ p: Project, _ role: String) -> String { readTail(of: LocalSharePaths.log(p, role)) }
    private func tunnelURLFromLog(_ p: Project) async -> String? {
        let observation = await processObservation(for: p)
        guard observation.generation == processProbeGeneration else { return nil }
        if p.isCustomTunnel, let stable = p.customPublicURL,
           observation.tunnelLoaded || observation.tunnelPID != nil {
            persistTunnelURL(stable, for: p)
            return stable
        }
        let url = observation.tunnelHealth.publicURL
        if let url { persistTunnelURL(url, for: p) }
        return url
    }
    private func verifyPublic(_ url: String, project: Project) async {
        guard publicChecks[project.id] == nil, let u = URL(string: url) else { return }
        let token = UUID()
        let generation = processProbeGeneration
        let process = tunnelSnapshots[project.id]?.process
        publicChecks[project.id] = token
        defer { if publicChecks[project.id] == token { publicChecks.removeValue(forKey: project.id) } }
        // Header-only probe: a full GET downloaded the whole shared app
        // (megabytes for a game) every 15 seconds.
        let status = await publicStatus(u)
        let ok = status.map { (200..<400).contains($0) } ?? false
        guard !Task.isCancelled, generation == processProbeGeneration,
              publicChecks[project.id] == token, tunnelSnapshots[project.id]?.process == process,
              let current = projects.first(where: { $0.id == project.id }),
              current.path == project.path, current.launchCommand == project.launchCommand, current.port == project.port,
              case .online(let currentPort, let currentURL) = runtime[project.id]?.status, currentURL == url else { return }
        let message = ok ? nil : PublicHealthMessage.text(for: status)
        runtime[project.id] = ProjectRuntime(status: .online(currentPort, url), message: message, verified: ok, healthChecked: true)
    }
    func recheckPublicLink(_ project: Project) async {
        guard case .online(_, let url) = runtime[project.id]?.status else { return }
        publicCheckDates[project.id] = Date()
        await verifyPublic(url, project: project)
    }
    func recreatePublicLink(_ project: Project) async {
        guard runtime[project.id]?.publicHealthFailed == true, !busy.contains(project.id),
              projects.contains(where: { $0.id == project.id }) else { return }
        if let cooldown = cloudflareCooldownMessage { notice = cooldown; return }
        await stopTunnel(project)
        guard let current = projects.first(where: { $0.id == project.id }) else { return }
        requestShare(current)
    }
    func copy(_ p: Project) {
        guard let value = url(p) else { notice = "Публичная ссылка сейчас не активна"; return }
        copyPublicLink(value, for: p)
    }
    func copyPublicLink(_ value: String, for project: Project) {
        guard url(project) == value else {
            notice = "Эта публичная ссылка уже не активна"
            return
        }
        copyToClipboard(value, success: "Публичная ссылка скопирована")
    }
    private func copyToClipboard(_ value: String, success: String) {
        NSPasteboard.general.clearContents()
        notice = NSPasteboard.general.setString(value, forType: .string) ? success : "Не удалось скопировать ссылку"
    }
    func open(_ value: String) { if let u = URL(string: value) { NSWorkspace.shared.open(u) } }
    func acceptWarning() { shareWarningAccepted = true; UserDefaults.standard.set(true, forKey: "shareWarningAccepted") }
    static let sensitivePorts: Set<Int> = [22, 25, 53, 1433, 2375, 3306, 5432, 5433, 5900, 6379, 9200, 11211, 27017]
    func requestShare(_ project: Project) {
        if !shareWarningAccepted {
            pendingShare = project; showShareConsent = true
            NSApp.activate(ignoringOtherApps: true); NSApp.windows.first?.makeKeyAndOrderFront(nil)
            return
        }
        continueShare(project)
    }
    private func continueShare(_ project: Project) {
        if let validation = TunnelPlanner.validationError(project: project, token: tunnelToken(for: project)) {
            error = validation
            return
        }
        if Self.sensitivePorts.contains(project.port), !approvedPorts.contains("\(project.id):\(project.port)") {
            pendingSensitivePort = (project, project.port); showSensitivePortWarning = true; return
        }
        start(project, share: true)
    }
    func approvePublicShare() {
        acceptWarning(); showShareConsent = false
        if let project = pendingShare { pendingShare = nil; continueShare(project) }
    }
    func approveSensitivePort() {
        guard let (project, port) = pendingSensitivePort else { return }
        approvedPorts.insert("\(project.id):\(port)"); pendingSensitivePort = nil; showSensitivePortWarning = false
        start(project, share: true)
    }
    func requestAutostart(_ project: Project, _ enabled: Bool) {
        guard enabled else { setAutostart(project, false); return }
        pendingAutoStart = project; requestShare(project)
    }
    func cancelShare() { pendingShare = nil; pendingSensitivePort = nil; pendingAutoStart = nil; showShareConsent = false; showSensitivePortWarning = false }
    func cancelDependencyInstall() {
        if pendingDependencies?.id == pendingAutoStart?.id { pendingAutoStart = nil }
        pendingDependencies = nil; pendingDependencyShare = false; showDependenciesPrompt = false
    }
    func installDependencies() {
        guard let project = pendingDependencies else { return }
        let share = pendingDependencyShare
        pendingDependencies = nil; pendingDependencyShare = false; showDependenciesPrompt = false
        busy.insert(project.id)
        stopRequested.remove(project.id)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // A dedicated install log: this used to truncate and overwrite the
        // server log, so the previous run's evidence disappeared on every install.
        let logPath = LocalSharePaths.log(project, "install").path
        let control = DependencyInstallControl()
        backgroundJobs[project.id] = control
        Task {
            let result = await DependencyInstaller.install(
                packageManager: project.packageManager,
                projectPath: project.path,
                logPath: logPath,
                home: home,
                control: control
            )
            backgroundJobs.removeValue(forKey: project.id)
            busy.remove(project.id)
            if control.isCancelled || result.cancelled {
                stopRequested.remove(project.id)
                notice = "Установка зависимостей прервана"
                await refresh()
                return
            }
            if stopRequested.remove(project.id) != nil {
                await refresh()
                return
            }

            if let errorMessage = result.errorMessage {
                error = "Не удалось запустить установку зависимостей: \(LogParser.redact(errorMessage))"
            } else if result.exitCode == 0 {
                // The user can remove or relocate a project while installation
                // runs. Never resurrect a removed project or start in a folder
                // other than the one where the dependencies were installed.
                guard let current = projects.first(where: { $0.id == project.id }) else {
                    await refresh()
                    return
                }
                guard current.path == project.path else {
                    error = "Путь проекта изменился во время установки. Запустите установку повторно для новой папки."
                    await refresh()
                    return
                }
                start(current, share: share)
            } else {
                error = "Не удалось установить зависимости. Проверьте интернет и логи проекта."
            }
            await refresh()
        }
    }
    func setKeepAwake(_ value: Bool) {
        keepAwake = value
        UserDefaults.standard.set(value, forKey: "keepAwake")
        Task { await updateAwake() }
    }
    private func updateAwake() async {
        // Only touch launchctl when the desired state actually changed; refresh()
        // calls this every 2 seconds per project. A dead or failed tunnel keeps
        // its job loaded but must not pin the Mac awake.
        let desired = keepAwake && runtime.values.contains { $0.status.isOnline || $0.status.isTunnelStarting }
        guard desired != awakeApplied else { return }
        awakeApplied = desired
        let label = "com.localshare.awake"
        let plist = LocalSharePaths.agents.appendingPathComponent(label + ".plist")
        let log = LocalSharePaths.logs.appendingPathComponent("awake.log")
        await Task.detached(priority: .utility) {
            if desired {
                if !LaunchService.loaded(label).0 {
                    try? LaunchService.install(label: label, program: ["/usr/bin/caffeinate", "-dimsu"], runAtLoad: true, keepAlive: true, out: log, err: log)
                    try? LaunchService.bootstrap(label: label)
                }
            } else {
                LaunchService.stop(label: label)
                try? FileManager.default.removeItem(at: plist)
            }
        }.value
    }
    func statusText(_ project: Project) -> (String, Color) {
        switch runtime[project.id]?.status ?? .stopped {
        case .stopped: return ("Остановлено", .secondary)
        case .starting: return ("Запуск…", .blue)
        case .localOnly: return ("Только локально", .orange)
        case .tunnelStarting: return ("Создаём ссылку…", .blue)
        case .online(_, _):
            if runtime[project.id]?.verified == true { return ("Сайт доступен", .green) }
            if runtime[project.id]?.healthChecked == true { return ("Сайт не отвечает", .orange) }
            return ("Проверяем ссылку…", .blue)
        case .error(let message): return (message, .red)
        }
    }
}

func makeQR(_ value: String, size: CGFloat = 300) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator(); filter.message = Data(value.utf8); filter.correctionLevel = "H"
    guard let raw = filter.outputImage else { return nil }
    let scale = size / raw.extent.width
    let output = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let rep = NSCIImageRep(ciImage: output); let image = NSImage(size: rep.size); image.addRepresentation(rep); return image
}
