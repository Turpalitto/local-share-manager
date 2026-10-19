import Foundation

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
    let cachedExternalPort: Int?
    let externalCacheIsFresh: Bool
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
}

struct ProjectPortResolution: Equatable, Sendable {
    let port: Int?
    let didScanExternalPort: Bool
    let externalPort: Int?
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
        return await withTaskGroup(of: ProjectRefreshObservation.self) { group in
            var iterator = inputs.makeIterator()
            for _ in 0..<min(4, inputs.count) {
                guard let input = iterator.next() else { break }
                group.addTask {
                    await Task.detached(priority: .utility) {
                        ProjectProcessInspector.observe(input)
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
                            ProjectProcessInspector.observe(input)
                        }.value
                    }
                }
            }
            return observations
        }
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
        let serverPID = LaunchService.pid(input.serverLabel)
        let tunnelLoaded = LaunchService.loaded(input.tunnelLabel).0
        let tunnelPID = tunnelLoaded ? LaunchService.pid(input.tunnelLabel) : nil
        let projectMissing = !FileManager.default.fileExists(atPath: input.projectPath)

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
                externalPort: nil
            )
        }

        let managedPort = serverPID == nil ? nil : listeningPort(for: input)
        let resolution = resolvePort(
            managedPort: managedPort,
            cachedExternalPort: input.cachedExternalPort,
            externalCacheIsFresh: input.externalCacheIsFresh
        ) {
            scanExternalPort(projectPath: input.projectPath, preferredPort: input.preferredPort)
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
            wifiReachable: resolution.port.map { isListeningOnWiFi($0) },
            didScanExternalPort: resolution.didScanExternalPort,
            externalPort: resolution.externalPort
        )
    }

    private static func listeningPort(for input: ProjectRefreshInput) -> Int? {
        guard let childText = try? String(contentsOfFile: input.childPIDPath, encoding: .utf8),
              let child = Int(childText) else { return nil }
        let ports = listeningPorts(pids: processTree(root: child))
        let preferred = ProjectPortAllocator.clamped(input.preferredPort)
        return ProjectPortAllocator.closestListeningPort(ports, preferred: preferred, in: portWindow(preferred))
    }

    private static func portWindow(_ preferred: Int) -> ClosedRange<Int> {
        let port = ProjectPortAllocator.clamped(preferred)
        return max(1, port - 20)...min(65535, port + 20)
    }

    private static func processTree(root: Int) -> [Int] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [root] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var parents: [Int: [Int]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, let pid = Int(fields[0]), let parentPID = Int(fields[1]) {
                parents[parentPID, default: []].append(pid)
            }
        }

        var result = [root]
        var index = 0
        while index < result.count {
            result += parents[result[index], default: []]
            index += 1
        }
        return result
    }

    private static func listeningPorts(pids: [Int]) -> [Int] {
        guard !pids.isEmpty else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-a", "-p", pids.map(String.init).joined(separator: ","), "-iTCP", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").dropFirst().compactMap { row in
            guard let match = row.range(of: #":(\d+) \(LISTEN\)$"#, options: .regularExpression) else { return nil }
            return row[match].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.last
        }
    }

    private static func isListeningOnWiFi(_ port: Int) -> Bool {
        guard let wifiAddress = LocalNetworkAccess.ipv4Address() else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").contains { line in
            guard let match = line.range(of: #"\bTCP\s+(\S+):\d+\s+\(LISTEN\)"#, options: .regularExpression),
                  let hostRange = line[match].range(of: #"(?<=TCP\s)(\S+)(?=:\d+\s+\(LISTEN\))"#, options: .regularExpression) else { return false }
            let host = String(line[hostRange])
            return host == "*" || host == "0.0.0.0" || host == wifiAddress
        }
    }

    private static func scanExternalPort(projectPath: String, preferredPort: Int) -> Int? {
        let preferred = ProjectPortAllocator.clamped(preferredPort)
        let lower = max(1, preferred - 20)
        let upper = min(preferred + 20, 65535)
        let candidatePorts = lower...upper
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(lower)-\(upper)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        for pid in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap({ Int($0) }) {
            let cwdProcess = Process()
            cwdProcess.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            cwdProcess.arguments = ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]
            let cwdPipe = Pipe()
            cwdProcess.standardOutput = cwdPipe
            cwdProcess.standardError = Pipe()
            guard (try? cwdProcess.run()) != nil else { continue }
            let cwd = String(decoding: cwdPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            cwdProcess.waitUntilExit()
            guard ProjectPathMatcher.lsofOutput(cwd, belongsToProjectAt: projectPath) else { continue }
            let ports = listeningPorts(pids: [pid])
            if let port = ProjectPortAllocator.closestListeningPort(ports, preferred: preferred, in: candidatePorts) {
                return port
            }
        }
        return nil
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
