import Foundation
import AppKit
import SwiftUI
import CoreImage.CIFilterBuiltins
import Observation
import Darwin

struct Project: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString.lowercased()
    var name: String
    var path: String
    var framework: String
    var packageManager: String
    var command: String
    var port: Int
    var favorite = false
    var autoStart = false
    var recentAt = Date()
    var idValue: String { id }

    enum CodingKeys: String, CodingKey { case id, name, path, framework, packageManager, command, port, favorite, autoStart, recentAt }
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
        recentAt = try container.decodeIfPresent(Date.self, forKey: .recentAt) ?? Date()
    }
}

enum ProjectStatus: Equatable {
    case stopped, starting, localOnly(Int), tunnelStarting(Int), online(Int, String), error(String)
}

struct ProjectRuntime: Equatable {
    var status: ProjectStatus = .stopped
    var message: String?
    var verified = false
    var healthChecked = false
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
    static let cloudflared = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cloudflared").path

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
    static func serverConfig(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-server.json") }
    static func urlFile(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-url.txt") }
    static func urlHistory(_ p: Project) -> URL { states.appendingPathComponent("\(projectComponent(p.id))-url-history.txt") }
    static func projectFiles(_ p: Project) -> [URL] {
        [
            plist(p, "server"), plist(p, "tunnel"), childPID(p), serverConfig(p),
            urlFile(p), urlHistory(p), log(p, "server"), log(p, "tunnel")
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
        return r.1.range(of: #"\bpid\s*=\s*(\d+)"#, options: .regularExpression).flatMap { match in
            let digits = r.1[match].split(whereSeparator: { !$0.isNumber }).last.map(String.init) ?? ""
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
    }
    static func bootstrap(label: String) throws {
        let pl = LocalSharePaths.agents.appendingPathComponent(label + ".plist")
        let existing = loaded(label).0
        if existing { _ = output(["bootout", "\(domain)/\(label)"]) }
        let result = output(["bootstrap", domain, pl.path])
        guard result.0 == 0 else { throw NSError(domain: "LocalShare", code: Int(result.0), userInfo: [NSLocalizedDescriptionKey: result.1.trimmingCharacters(in: .whitespacesAndNewlines)]) }
        _ = output(["kickstart", "\(domain)/\(label)"])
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
    private var manuallyStoppedTunnels: Set<String> = []
    private var publicCheckDates: [String: Date] = [:]
    private var externalPortCache: [String: (port: Int?, scannedAt: Date)] = [:]
    private var stopRequested: Set<String> = []
    private var refreshInProgress = false
    private var processProbeGeneration = 0
    private var awakeApplied: Bool?
    var tunnelManaged: [String: Bool] = [:]

    var cloudflareCooldownMessage: String? {
        let file = LocalSharePaths.states.appendingPathComponent("cloudflare-cooldown.json")
        guard let data = try? Data(contentsOf: file),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = value["expiresAt"] as? Double,
              timestamp > Date().timeIntervalSince1970 else { return nil }
        let date = Date(timeIntervalSince1970: timestamp)
        return "Cloudflare: лимит запросов (429). Повтор после \(date.formatted(date: .omitted, time: .standard))."
    }

    init() { load() }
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
        for p in projects { syncAgents(p) }
        Task { await refresh() }
    }
    func save() {
        if let data = try? JSONEncoder().encode(projects) { try? data.write(to: LocalSharePaths.projectsFile, options: .atomic) }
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
            if previous.path != project.path || previous.port != project.port || previous.command != project.command || previous.framework != project.framework || previous.packageManager != project.packageManager {
                processProbeGeneration += 1
                externalPortCache.removeValue(forKey: project.id)
                publicCheckDates.removeValue(forKey: project.id)
            }
            projects[i] = project
            save()
        }
        if shouldSync { syncAgents(project) }
    }
    func remove(_ project: Project) {
        stop(project)
        for file in LocalSharePaths.projectFiles(project) { try? FileManager.default.removeItem(at: file) }
        projects.removeAll { $0.id == project.id }
        runtime.removeValue(forKey: project.id)
        wifiReachable.removeValue(forKey: project.id)
        tunnelManaged.removeValue(forKey: project.id)
        externalPortCache.removeValue(forKey: project.id)
        publicCheckDates.removeValue(forKey: project.id)
        manuallyStoppedTunnels.remove(project.id)
        approvedPorts = Set(approvedPorts.filter { !$0.hasPrefix("\(project.id):") })
        stopRequested.remove(project.id)
        save()
    }
    func toggleFavorite(_ project: Project) { guard var p = projects.first(where: {$0.id == project.id}) else { return }; p.favorite.toggle(); edit(p) }
    func setAutostart(_ project: Project, _ value: Bool) {
        guard var p = projects.first(where: {$0.id == project.id}) else { return }
        p.autoStart = value; edit(p)
        syncAgents(p)
        notice = value ? "Будет запускаться при входе в Mac" : "Автозапуск отключён"
    }
    private func updateRunAtLoad(project p: Project, role: String, program: [String]) {
        let lbl = LocalSharePaths.label(p, role)
        guard LaunchService.loaded(lbl).0 || FileManager.default.fileExists(atPath: LocalSharePaths.plist(p, role).path) else { return }
        try? LaunchService.install(label: lbl, program: program, runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, role), err: LocalSharePaths.log(p, role), throttleInterval: role == "tunnel" ? 3600 : nil)
    }
    /// Re-syncs installed LaunchAgent plists after project settings changed so
    /// a later autostart/KeepAlive relaunch cannot run a stale command or point
    /// the tunnel at the wrong port (the EADDRINUSE-on-5000 regression). When
    /// the installed program arguments actually differ and the job is loaded,
    /// the job is kickstarted so the change takes effect immediately.
    func syncAgents(_ p: Project) {
        guard let stored = projects.first(where: { $0.id == p.id }) else { return }
        processProbeGeneration += 1
        syncAgent(stored, role: "server", program: [LocalSharePaths.helper, stored.path, stored.command, LocalSharePaths.childPID(stored).path])
        syncAgent(stored, role: "tunnel", program: [LocalSharePaths.cloudflared, "tunnel", "--url", "http://localhost:\(stored.port)", "--http-host-header", "localhost", "--protocol", "http2", "--no-autoupdate"])
    }
    private func syncAgent(_ p: Project, role: String, program: [String]) {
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
    private func installedProgram(_ p: Project, role: String) -> [String]? {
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
            projectCommand: project.command,
            preferredPort: project.port,
            serverLabel: LocalSharePaths.label(project, "server"),
            tunnelLabel: LocalSharePaths.label(project, "tunnel"),
            childPIDPath: LocalSharePaths.childPID(project).path,
            cachedExternalPort: cacheIsFresh ? cached?.port : nil,
            externalCacheIsFresh: cacheIsFresh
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
                  p.command == observation.projectCommand,
                  p.port == observation.preferredPort else { continue }
            updateExternalPortCache(from: observation)
            tunnelManaged[p.id] = observation.tunnelLoaded
            if observation.projectMissing {
                runtime[p.id] = ProjectRuntime(status: .error("Папка проекта не найдена"))
                continue
            }

            if let port = observation.listeningPort {
                wifiReachable[p.id] = observation.wifiReachable ?? false
                let url = readTunnelURL(p)
                if observation.tunnelPID != nil, let url {
                    let old = runtime[p.id]
                    let isSameURL: Bool = { if case .online(_, let previous) = old?.status { return previous == url }; return false }()
                    let checked = isSameURL ? (old?.healthChecked ?? false) : false
                    runtime[p.id] = ProjectRuntime(status: .online(port, url), verified: isSameURL && (old?.verified ?? false), healthChecked: checked)
                    if Date().timeIntervalSince(publicCheckDates[p.id] ?? .distantPast) >= 15 {
                        publicCheckDates[p.id] = Date()
                        Task { await verifyPublic(url, project: p, port: port) }
                    }
                } else if observation.tunnelPID != nil {
                    let log = lastLog(p, "tunnel").lowercased()
                    if let message = tunnelFailureMessage(log) {
                        runtime[p.id] = ProjectRuntime(status: .localOnly(port), message: message)
                    } else { runtime[p.id] = ProjectRuntime(status: .tunnelStarting(port)) }
                } else if observation.tunnelLoaded, !manuallyStoppedTunnels.contains(p.id), let message = tunnelFailureMessage(lastLog(p, "tunnel").lowercased()) {
                    runtime[p.id] = ProjectRuntime(status: .localOnly(port), message: message)
                } else {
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
        updateAwake()
    }
    func wifiURL(_ port: Int) -> String? { LocalNetworkAccess.ipv4Address().map { "http://\($0):\(port)" } }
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
        guard FileManager.default.fileExists(atPath: project.path) else { error = "Папка проекта не найдена. Откройте ••• → Locate Folder."; return }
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
                if port == nil {
                    let serverLabel = LocalSharePaths.label(p, "server")
                    var inUse = await listeningPortsInUse()
                    if aborted(p) { busy.remove(project.id); await refresh(); return }
                    guard let firstPort = availablePort(startingAt: p.port, inUse: inUse) else {
                        throw NSError(domain: "LocalShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не нашёл свободный порт рядом с \(p.port). Укажите порт в настройках проекта."])
                    }
                    let firstCommand = ProjectPortCommand.applying(port: firstPort, to: p.command, framework: p.framework, packageManager: p.packageManager)
                    if firstPort != p.port || firstCommand != p.command {
                        if LaunchService.loaded(serverLabel).0 { LaunchService.stop(label: serverLabel) }
                        p.port = firstPort
                        p.command = firstCommand
                        edit(p)
                    } else if occupiedPortInServerLog(p) != nil {
                        // A stale KeepAlive service may still be queued after a failed start.
                        LaunchService.stop(label: serverLabel)
                    }

                    var retryCount = 0
                    try startServer(p)
                    while port == nil {
                        var conflictPort: Int?
                        for _ in 0..<40 {
                            try await Task.sleep(for: .milliseconds(500))
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            port = await currentPort(project: p)
                            if aborted(p) { busy.remove(project.id); await refresh(); return }
                            if port != nil { break }
                            if let failedPort = occupiedPortInServerLog(p) { conflictPort = failedPort; break }
                            if LaunchService.pid(serverLabel) == nil { break }
                        }
                        guard port == nil, let failedPort = conflictPort else { break }
                        LaunchService.stop(label: serverLabel)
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
                        try startServer(p)
                    }
                }
                guard let localPort = port else {
                    let serverLabel = LocalSharePaths.label(p, "server")
                    if let occupiedPort = occupiedPortInServerLog(p) {
                        LaunchService.stop(label: serverLabel)
                        throw NSError(domain: "LocalShare", code: Int(EADDRINUSE), userInfo: [NSLocalizedDescriptionKey: "Порт \(occupiedPort) занят. Менеджер остановил повторные запуски, чтобы не оставлять фоновый процесс в цикле."])
                    }
                    // KeepAlive would otherwise relaunch a command that failed
                    // to start indefinitely, potentially growing its log forever.
                    LaunchService.stop(label: serverLabel)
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
                    if !FileManager.default.fileExists(atPath: LocalSharePaths.cloudflared) { throw NSError(domain: "LocalShare", code: 2, userInfo: [NSLocalizedDescriptionKey: "cloudflared не найден в ~/.local/bin/cloudflared."]) }
                    try startTunnel(p, port: localPort)
                    var found: String?
                    for _ in 0..<60 {
                        try await Task.sleep(for: .milliseconds(500))
                        if aborted(p) { busy.remove(project.id); await refresh(); return }
                        found = readTunnelURL(p); if found != nil { break }; if LaunchService.pid(LocalSharePaths.label(p, "tunnel")) == nil { break }
                    }
                    guard let url = found else {
                        LaunchService.stop(label: LocalSharePaths.label(p, "tunnel"))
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
    private func occupiedPortInServerLog(_ project: Project) -> Int? {
        let log = lastLog(project, "server")
        // Conflict without a port in the message (Python's Errno 48): assume
        // the configured port — that is the one we asked the server to bind.
        return LogParser.occupiedPort(in: log) ?? (LogParser.hasAddressConflict(log) ? project.port : nil)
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
        var request = URLRequest(url: url); request.timeoutInterval = 3
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse).map { (200..<500).contains($0.statusCode) } ?? false
        } catch { return false }
    }
    private func startServer(_ p: Project) throws {
        try installHelper()
        try FileManager.default.createDirectory(at: LocalSharePaths.states, withIntermediateDirectories: true)
        let label = LocalSharePaths.label(p, "server")
        let loaded = LaunchService.loaded(label).0
        if !loaded { try? Data().write(to: LocalSharePaths.log(p, "server"), options: .atomic) }
        let program = [LocalSharePaths.helper, p.path, p.command, LocalSharePaths.childPID(p).path]
        let argumentsChanged = installedProgram(p, role: "server").map { $0 != program } ?? true
        try LaunchService.install(label: label, program: program, runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, "server"), err: LocalSharePaths.log(p, "server"))
        if loaded && argumentsChanged {
            // A loaded job still runs its old in-memory definition (the stale
            // KeepAlive command that caused EADDRINUSE). Force a clean reload.
            _ = LaunchService.output(["bootout", "\(LaunchService.domain)/\(label)"])
        }
        try bootstrapIfNeeded(p, role: "server")
    }
    private func installHelper() throws {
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
    private func startTunnel(_ p: Project, port: Int) throws {
        let label = LocalSharePaths.label(p, "tunnel")
        if LaunchService.pid(label) != nil { return }
        if let message = cloudflareCooldownMessage {
            throw NSError(domain: "LocalShare", code: 429, userInfo: [NSLocalizedDescriptionKey: message])
        }
        manuallyStoppedTunnels.remove(p.id)
        if let old = readTunnelURL(p) {
            let history = LocalSharePaths.urlHistory(p)
            let previous = (try? String(contentsOf: history, encoding: .utf8)) ?? ""
            let lines = (previous + "\(Date().formatted()) Expired  \(old)\n").split(separator: "\n").suffix(5)
            try? lines.joined(separator: "\n").appending("\n").write(to: history, atomically: true, encoding: .utf8)
        }
        let u = LocalSharePaths.urlFile(p); try? FileManager.default.removeItem(at: u)
        try FileManager.default.createDirectory(at: LocalSharePaths.logs, withIntermediateDirectories: true)
        try Data().write(to: LocalSharePaths.log(p, "tunnel"), options: .atomic)
        if LaunchService.loaded(label).0 {
            // Reload from disk so the tunnel always proxies the current port,
            // then start it (bootout + bootstrap; kickstart would reuse stale args).
            try LaunchService.install(label: label, program: [LocalSharePaths.cloudflared, "tunnel", "--url", "http://localhost:\(port)", "--http-host-header", "localhost", "--protocol", "http2", "--no-autoupdate"], runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, "tunnel"), err: LocalSharePaths.log(p, "tunnel"), throttleInterval: 3600)
            try LaunchService.bootstrap(label: label)
            return
        }
        try LaunchService.install(label: label, program: [LocalSharePaths.cloudflared, "tunnel", "--url", "http://localhost:\(port)", "--http-host-header", "localhost", "--protocol", "http2", "--no-autoupdate"], runAtLoad: p.autoStart, keepAlive: true, out: LocalSharePaths.log(p, "tunnel"), err: LocalSharePaths.log(p, "tunnel"), throttleInterval: 3600)
        try bootstrapIfNeeded(p, role: "tunnel")
    }
    private func bootstrapIfNeeded(_ p: Project, role: String) throws {
        let label = LocalSharePaths.label(p, role)
        if LaunchService.loaded(label).0 { return }
        try LaunchService.bootstrap(label: label)
    }
    func stop(_ p: Project) {
        processProbeGeneration += 1
        stopRequested.insert(p.id)
        externalPortCache.removeValue(forKey: p.id)
        LaunchService.stop(label: LocalSharePaths.label(p, "tunnel"))
        LaunchService.stop(label: LocalSharePaths.label(p, "server"))
        try? FileManager.default.removeItem(at: LocalSharePaths.childPID(p))
        try? FileManager.default.removeItem(at: LocalSharePaths.urlFile(p))
        runtime[p.id] = ProjectRuntime(status: .stopped)
        notice = "\(p.name): остановлено"
        updateAwake()
    }
    func tunnelIsManaged(_ p: Project) -> Bool { LaunchService.loaded(LocalSharePaths.label(p, "tunnel")).0 }
    func stopTunnel(_ p: Project) {
        processProbeGeneration += 1
        LaunchService.stop(label: LocalSharePaths.label(p, "tunnel"))
        manuallyStoppedTunnels.insert(p.id)
        try? FileManager.default.removeItem(at: LocalSharePaths.urlFile(p))
        let port: Int? = {
            switch runtime[p.id]?.status {
            case .localOnly(let value), .tunnelStarting(let value), .online(let value, _): return value
            default: return nil
            }
        }()
        runtime[p.id] = ProjectRuntime(status: port.map { ProjectStatus.localOnly($0) } ?? .stopped, message: port == nil ? nil : "Туннель остановлен; локальный проект продолжает работать.")
        notice = "Туннель для «\(p.name)» остановлен"
        updateAwake()
    }
    func stopAll() { for p in projects { stop(p) } }
    func url(_ p: Project) -> String? {
        // SwiftUI calls this from MenuBarView while rendering. Keep it purely
        // in-memory; launchctl is synchronous and must never run in a view getter.
        guard let state = runtime[p.id], case .online(_, let value) = state.status else { return nil }
        return value
    }
    func showLogs(_ p: Project) { NSWorkspace.shared.activateFileViewerSelecting([LocalSharePaths.log(p, "server"), LocalSharePaths.log(p, "tunnel")]) }
    func logText(_ p: Project, _ role: String) -> String {
        let text = lastLog(p, role)
        let recent = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(500).joined(separator: "\n")
        return LogParser.redact(recent)
    }
    func clearLogs(_ p: Project) {
        var cleared = true
        for role in ["server", "tunnel"] {
            if !truncateFileInPlace(LocalSharePaths.log(p, role)) { cleared = false }
        }
        if cleared { notice = "Логи очищены" }
        else { error = "Не удалось очистить логи" }
    }
    private func lastLog(_ p: Project, _ role: String) -> String { readTail(of: LocalSharePaths.log(p, role)) }
    private func tunnelFailureMessage(_ log: String) -> String? { LogParser.tunnelFailureMessage(log) }
    private func readTunnelURL(_ p: Project) -> String? {
        guard let url = LogParser.tunnelURL(in: lastLog(p, "tunnel")) else { return nil }
        try? (url + "\n").write(to: LocalSharePaths.urlFile(p), atomically: true, encoding: .utf8)
        return url
    }
    private func verifyPublic(_ url: String, project: Project, port: Int) async {
        guard let u = URL(string: url) else { return }
        var request = URLRequest(url: u); request.timeoutInterval = 8; request.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let ok = (response as? HTTPURLResponse).map { (200..<400).contains($0.statusCode) } ?? false
            await MainActor.run { if case .online(let currentPort, let currentURL) = self.runtime[project.id]?.status, currentURL == url { self.runtime[project.id] = ProjectRuntime(status: .online(currentPort, url), verified: ok, healthChecked: true) } }
        } catch {
            await MainActor.run { if case .online(let currentPort, let currentURL) = self.runtime[project.id]?.status, currentURL == url { self.runtime[project.id] = ProjectRuntime(status: .online(currentPort, url), verified: false, healthChecked: true) } }
        }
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
        let logPath = LocalSharePaths.log(project, "server").path
        Task {
            let result = await DependencyInstaller.install(
                packageManager: project.packageManager,
                projectPath: project.path,
                logPath: logPath,
                home: home
            )
            busy.remove(project.id)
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
    func setKeepAwake(_ value: Bool) { keepAwake = value; UserDefaults.standard.set(value, forKey: "keepAwake"); updateAwake() }
    private func updateAwake() {
        // Only touch launchctl when the desired state actually changed; refresh()
        // calls this every 2 seconds per project.
        let desired = keepAwake && projects.contains { tunnelManaged[$0.id] == true }
        guard desired != awakeApplied else { return }
        awakeApplied = desired
        let label = "com.localshare.awake", plist = LocalSharePaths.agents.appendingPathComponent(label + ".plist")
        if desired {
            if !LaunchService.loaded(label).0 {
                try? LaunchService.install(label: label, program: ["/usr/bin/caffeinate", "-dimsu"], runAtLoad: true, keepAlive: true, out: LocalSharePaths.logs.appendingPathComponent("awake.log"), err: LocalSharePaths.logs.appendingPathComponent("awake.log"))
                try? LaunchService.bootstrap(label: label)
            }
        } else { LaunchService.stop(label: label); try? FileManager.default.removeItem(at: plist) }
    }
    func prepareOnboardingShare(_ project: Project) { acceptWarning(); start(project, share: true) }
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
