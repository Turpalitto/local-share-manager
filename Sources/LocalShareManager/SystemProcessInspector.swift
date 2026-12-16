import Foundation
import Darwin

/// The immutable input needed for process inspection, copied on the main actor
/// before the blocking system calls are dispatched to a detached task.
struct ProjectRefreshInput: Sendable {
    let generation: Int
    let projectID: String
    let projectPath: String
    let projectCommand: String
    let preferredPort: Int
    let serverLabel: String
    let tunnelLabel: String
    let childPIDPath: String
    let tunnelLogPath: String
    let serverLogPath: String
    let cloudflaredPath: String
    let cachedExternalPort: Int?
    let externalCacheIsFresh: Bool
    let tunnelStatePath: String
    let tunnelSnapshot: TunnelSnapshot?
    /// PIDs of jobs started directly by the app when launchd was unavailable.
    let directServerPID: Int?
    let directTunnelPID: Int?
}

struct ProjectRefreshObservation: Sendable {
    let generation: Int
    let projectID: String
    let projectPath: String
    let projectCommand: String
    let preferredPort: Int
    let projectMissing: Bool
    let serverPID: Int?
    let tunnelLoaded: Bool
    let tunnelPID: Int?
    let listeningPort: Int?
    let wifiReachable: Bool?
    let didScanExternalPort: Bool
    let externalPort: Int?
    /// Classified in the detached probe: reading and parsing the tunnel log on
    /// the main actor every two seconds was a measurable cost.
    let tunnelHealth: TunnelHealth
    let tunnelSnapshot: TunnelSnapshot?
    let retryAfterSeconds: Int?
    let wifiAddress: String?
    let cloudflaredInstalled: Bool
    let rotatedLogs: Bool
}

struct ProjectPortResolution: Equatable, Sendable {
    let port: Int?
    let didScanExternalPort: Bool
    let externalPort: Int?
}

/// One local TCP endpoint a process listens on, as reported by `lsof`.
struct ListenerEndpoint: Equatable, Sendable {
    let host: String
    let port: Int

    /// `*`, `0.0.0.0` and `::` accept connections on every interface; a
    /// concrete address (127.0.0.1, one Wi-Fi IP) only on itself.
    var isWildcard: Bool { host == "*" || host == "0.0.0.0" || host == "::" }

    func reachableFrom(wifiAddress: String?) -> Bool {
        if isWildcard { return true }
        guard let wifiAddress else { return false }
        return host == wifiAddress
    }
}

/// Machine facts gathered once per refresh and shared by every project's
/// probe. Each project used to spawn its own `ps` and up to two `lsof` runs,
/// so N projects cost N process tables and N listener scans every 2 seconds.
struct SystemProcessSnapshot: Sendable {
    /// pid → ppid edges from one `ps -axo pid=,ppid=` pass.
    let parents: [Int: [Int]]
    /// pid → local listening endpoints from one system-wide `lsof` pass.
    let listeners: [Int: [ListenerEndpoint]]
    /// One `getifaddrs` for the whole refresh instead of one per project.
    let wifiAddress: String?

    static let empty = SystemProcessSnapshot(parents: [:], listeners: [:], wifiAddress: nil)
}

/// Parses the field output of `lsof -Fpn`, which the shared snapshot collects:
/// `p<pid>` opens a process, `f<fd>` labels a socket and `n<host:port>` names
/// it. Pure so tests can feed it real captured output.
enum SystemSnapshotParser {
    static func listeners(fromFieldOutput text: String) -> [Int: [ListenerEndpoint]] {
        var result: [Int: [ListenerEndpoint]] = [:]
        var pid: Int?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let marker = line.first else { continue }
            switch marker {
            case "p":
                pid = Int(line.dropFirst())
            case "n":
                guard let current = pid, let endpoint = endpoint(fromName: String(line.dropFirst())) else { continue }
                var endpoints = result[current, default: []]
                // The same socket often appears for IPv4 and IPv6.
                if !endpoints.contains(endpoint) { endpoints.append(endpoint) }
                result[current] = endpoints
            default:
                // `f` and anything else lsof emits carry no port information.
                continue
            }
        }
        return result
    }

    /// `*:5173`, `127.0.0.1:8000`, `[::1]:8080` → host and port.
    static func endpoint(fromName name: String) -> ListenerEndpoint? {
        guard let colon = name.lastIndex(of: ":"),
              let port = Int(name[name.index(after: colon)...]),
              (1...65535).contains(port) else { return nil }
        var host = String(name[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return ListenerEndpoint(host: host, port: port)
    }
}

/// Blocking launchctl/lsof/ps operations used by periodic project refresh.
/// This type has no access to ProjectStore state and is safe to call off-main.
enum ProjectProcessInspector {
    static func resolvePort(
        managedPort: Int?,
        cachedExternalPort: Int?,
        externalCacheIsFresh: Bool,
        scanExternalPort: () -> Int?
    ) -> ProjectPortResolution {
        if let managedPort {
            return ProjectPortResolution(port: managedPort, didScanExternalPort: false, externalPort: nil)
        }
        if externalCacheIsFresh {
            return ProjectPortResolution(port: cachedExternalPort, didScanExternalPort: false, externalPort: nil)
        }
        let scannedPort = scanExternalPort()
        return ProjectPortResolution(port: scannedPort, didScanExternalPort: true, externalPort: scannedPort)
    }

    static func observeAll(_ inputs: [ProjectRefreshInput]) async -> [ProjectRefreshObservation] {
        guard !inputs.isEmpty else { return [] }
        // One process table, one listener scan and one interface lookup for
        // the whole refresh, shared by every project probe below.
        let shared = await Task.detached(priority: .utility) { sharedSnapshot() }.value
        return await withTaskGroup(of: ProjectRefreshObservation.self) { group in
            var iterator = inputs.makeIterator()
            for _ in 0..<min(4, inputs.count) {
                guard let input = iterator.next() else { break }
                group.addTask {
                    await Task.detached(priority: .utility) {
                        ProjectProcessInspector.observe(input, shared: shared)
                    }.value
                }
            }

            var observations: [ProjectRefreshObservation] = []
            observations.reserveCapacity(inputs.count)
            while let observation = await group.next() {
                observations.append(observation)
                if let input = iterator.next() {
                    group.addTask {
                        await Task.detached(priority: .utility) {
                            ProjectProcessInspector.observe(input, shared: shared)
                        }.value
                    }
                }
            }
            return observations
        }
    }

    /// The shared facts for a single on-demand probe (start, tunnel check).
    /// Bulk refreshes use `observeAll`, which collects them once.
    static func sharedSnapshot() -> SystemProcessSnapshot {
        SystemProcessSnapshot(
            parents: processTable(),
            listeners: listeningEndpoints(),
            wifiAddress: LocalNetworkAccess.ipv4Address()
        )
    }

    static func listeningPortsInUse() -> Set<Int> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { row in
            guard let range = row.range(of: #":(\d+) \(LISTEN\)$"#, options: .regularExpression) else { return nil }
            return Int(row[range].split(whereSeparator: { !$0.isNumber }).last ?? "")
        })
    }

    static func observe(_ input: ProjectRefreshInput) -> ProjectRefreshObservation {
        observe(input, shared: sharedSnapshot())
    }

    static func observe(_ input: ProjectRefreshInput, shared: SystemProcessSnapshot) -> ProjectRefreshObservation {
        // One `launchctl print` per label: `loaded` plus a second `pid` call on
        // the tunnel label used to launch launchctl twice for the same job.
        let serverJob = LaunchService.job(input.serverLabel)
        let tunnelJob = LaunchService.job(input.tunnelLabel)
        let serverPID = serverJob.pid ?? input.directServerPID
        // A direct child counts as loaded for every health/classification path.
        let tunnelLoaded = tunnelJob.loaded || input.directTunnelPID != nil
        let tunnelPID = tunnelJob.pid ?? input.directTunnelPID
        let projectMissing = !FileManager.default.fileExists(atPath: input.projectPath)
        let wifiAddress = shared.wifiAddress

        // Bounded logs: a crash-looping cloudflared produced 3.4 MB of retry
        // noise in one day, and every refresh re-read its tail.
        let tunnelLog = URL(fileURLWithPath: input.tunnelLogPath)
        let serverLog = URL(fileURLWithPath: input.serverLogPath)
        let tunnel = TunnelLogInspector.observe(
            log: tunnelLog,
            stateFile: URL(fileURLWithPath: input.tunnelStatePath),
            process: tunnelPID.flatMap { tunnelProcessIdentity(pid: $0) },
            loaded: tunnelLoaded,
            cached: input.tunnelSnapshot
        )
        let rotatedTunnel = LogRetention.rotateIfNeeded(tunnelLog)
        let rotatedServer = LogRetention.rotateIfNeeded(serverLog)
        var snapshot = tunnel.snapshot
        if rotatedTunnel { snapshot?.offset = 0; snapshot?.partialLine = "" }

        let cloudflaredInstalled = FileManager.default.isExecutableFile(atPath: input.cloudflaredPath)

        guard !projectMissing else {
            return ProjectRefreshObservation(
                generation: input.generation,
                projectID: input.projectID,
                projectPath: input.projectPath,
                projectCommand: input.projectCommand,
                preferredPort: input.preferredPort,
                projectMissing: true,
                serverPID: serverPID,
                tunnelLoaded: tunnelLoaded,
                tunnelPID: tunnelPID,
                listeningPort: nil,
                wifiReachable: nil,
                didScanExternalPort: false,
                externalPort: nil,
                tunnelHealth: tunnel.health,
                tunnelSnapshot: snapshot,
                retryAfterSeconds: tunnel.retryAfterSeconds,
                wifiAddress: wifiAddress,
                cloudflaredInstalled: cloudflaredInstalled,
                rotatedLogs: rotatedTunnel || rotatedServer
            )
        }

        let managedPort = serverPID.flatMap { listeningPort(for: input, agentPID: $0, shared: shared) }
        let resolution = resolvePort(
            managedPort: managedPort,
            cachedExternalPort: input.cachedExternalPort,
            externalCacheIsFresh: input.externalCacheIsFresh
        ) {
            scanExternalPort(projectPath: input.projectPath, preferredPort: input.preferredPort, shared: shared)
        }

        return ProjectRefreshObservation(
            generation: input.generation,
            projectID: input.projectID,
            projectPath: input.projectPath,
            projectCommand: input.projectCommand,
            preferredPort: input.preferredPort,
            projectMissing: false,
            serverPID: serverPID,
            tunnelLoaded: tunnelLoaded,
            tunnelPID: tunnelPID,
            listeningPort: resolution.port,
            wifiReachable: resolution.port.map { isListeningOnWiFi($0, wifiAddress: wifiAddress, shared: shared) },
            didScanExternalPort: resolution.didScanExternalPort,
            externalPort: resolution.externalPort,
            tunnelHealth: tunnel.health,
            tunnelSnapshot: snapshot,
            retryAfterSeconds: tunnel.retryAfterSeconds,
            wifiAddress: wifiAddress,
            cloudflaredInstalled: cloudflaredInstalled,
            rotatedLogs: rotatedTunnel || rotatedServer
        )
    }

    private static func tunnelProcessIdentity(pid: Int) -> TunnelProcessIdentity? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { return nil }
        let start = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        return TunnelProcessIdentity(pid: pid, startedAt: Date(timeIntervalSince1970: start))
    }

    private static func listeningPort(for input: ProjectRefreshInput, agentPID: Int, shared: SystemProcessSnapshot) -> Int? {
        guard let childText = try? String(contentsOfFile: input.childPIDPath, encoding: .utf8),
              let child = Int(childText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        // A recycled PID must not be mistaken for the supervised server: the
        // pid file can outlive a crash, and the new owner may listen elsewhere.
        if !ProcessTree.descendants(of: agentPID, in: shared.parents).contains(child) { return nil }
        let ports = ProcessTree.descendants(of: child, in: shared.parents)
            .flatMap { shared.listeners[$0] ?? [] }
            .map(\.port)
        let preferred = ProjectPortAllocator.clamped(input.preferredPort)
        return ProjectPortAllocator.closestListeningPort(ports, preferred: preferred, in: portWindow(preferred))
    }

    private static func portWindow(_ preferred: Int) -> ClosedRange<Int> {
        let port = ProjectPortAllocator.clamped(preferred)
        return max(1, port - 20)...min(65535, port + 20)
    }

    /// System-wide listener table: one `lsof` pass per refresh instead of one
    /// per project (managed port lookup, Wi-Fi reachability and the external
    /// port window all read from it).
    private static func listeningEndpoints() -> [Int: [ListenerEndpoint]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return SystemSnapshotParser.listeners(fromFieldOutput: String(decoding: data, as: UTF8.self))
    }

    private static func processTable() -> [Int: [Int]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessTree.parse(String(decoding: data, as: UTF8.self))
    }

    private static func isListeningOnWiFi(_ port: Int, wifiAddress: String?, shared: SystemProcessSnapshot) -> Bool {
        shared.listeners.values.joined().contains { $0.port == port && $0.reachableFrom(wifiAddress: wifiAddress) }
    }

    private static func scanExternalPort(projectPath: String, preferredPort: Int, shared: SystemProcessSnapshot) -> Int? {
        let preferred = ProjectPortAllocator.clamped(preferredPort)
        let lower = max(1, preferred - 20)
        let upper = min(preferred + 20, 65535)
        let candidatePorts = lower...upper
        // The window is filtered out of the shared table instead of paying for
        // its own `lsof` run; only the per-candidate cwd check still spawns.
        for pid in shared.listeners.keys.sorted() {
            guard let endpoints = shared.listeners[pid] else { continue }
            let inWindow = endpoints.map(\.port).filter { candidatePorts.contains($0) }
            guard !inWindow.isEmpty, cwd(pid, belongsToProjectAt: projectPath) else { continue }
            if let port = ProjectPortAllocator.closestListeningPort(inWindow, preferred: preferred, in: candidatePorts) {
                return port
            }
        }
        return nil
    }

    private static func cwd(_ pid: Int, belongsToProjectAt projectPath: String) -> Bool {
        let cwdProcess = Process()
        cwdProcess.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        cwdProcess.arguments = ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]
        let cwdPipe = Pipe()
        cwdProcess.standardOutput = cwdPipe
        cwdProcess.standardError = Pipe()
        guard (try? cwdProcess.run()) != nil else { return false }
        let cwd = String(decoding: cwdPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        cwdProcess.waitUntilExit()
        return ProjectPathMatcher.lsofOutput(cwd, belongsToProjectAt: projectPath)
    }
}

enum CloudflaredVersionReader {
    static func version(at path: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return "Not found" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
