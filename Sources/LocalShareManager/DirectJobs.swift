import Darwin
import Foundation

/// Supervises project and tunnel processes directly from the app when launchd
/// is not usable (sandboxed shells, restricted machines, CI). LaunchAgents stay
/// the primary mechanism — they survive quitting the app — but a failed
/// `launchctl bootstrap` no longer leaves the user without a working share.
final class DirectJobRegistry: @unchecked Sendable {
    static let shared = DirectJobRegistry()

    private let lock = NSLock()
    private var processes: [String: Process] = [:]

    /// Takes ownership of a freshly started process. A previous process under
    /// the same label is terminated so two servers never fight for one port.
    func register(_ process: Process, label: String) {
        lock.lock()
        let previous = processes.updateValue(process, forKey: label)
        lock.unlock()
        if let previous, previous !== process, previous.isRunning { Self.terminate(previous) }
    }

    /// Forgets `process` when it exited on its own, without dropping a newer
    /// process that replaced it under the same label.
    func unregister(_ process: Process, label: String) {
        lock.lock()
        if processes[label] === process { processes.removeValue(forKey: label) }
        lock.unlock()
    }

    func pid(for label: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let process = processes[label], process.isRunning else { return nil }
        return Int(process.processIdentifier)
    }

    func isRunning(_ label: String) -> Bool { pid(for: label) != nil }

    func hasRunningJobs() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return processes.values.contains { $0.isRunning }
    }

    func stop(_ label: String) {
        lock.lock()
        let process = processes.removeValue(forKey: label)
        lock.unlock()
        if let process { Self.terminate(process) }
    }

    func stopAll() {
        lock.lock()
        let all = processes
        processes.removeAll()
        lock.unlock()
        for process in all.values { Self.terminate(process) }
    }

    /// SIGTERM first, SIGKILL if the process ignores it.
    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}

/// Starts the same commands a LaunchAgent would run, but as direct children of
/// the app. Blocking file/process work; call from a detached task.
enum DirectJobLauncher {
    static func environment(home: String) -> [String: String] {
        [
            "HOME": home,
            "PATH": "\(home)/.local/bin:\(home)/.local/share/pnpm:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        ]
    }

    /// Runs the C supervisor (`LocalShareAgent`) so the project command still
    /// gets its own process group and signals are forwarded to the whole tree.
    static func launchServer(project: Project, helper: String, logURL: URL, home: String) throws -> Int {
        let logHandle = try prepareLog(logURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = [project.path, project.launchCommand, LocalSharePaths.childPID(project).path]
        process.currentDirectoryURL = URL(fileURLWithPath: project.path, isDirectory: true)
        process.environment = environment(home: home)
        process.standardOutput = logHandle
        process.standardError = logHandle
        return try start(process, label: LocalSharePaths.label(project, "server"))
    }

    static func launchTunnel(plan: TunnelLaunchPlan, label: String, logURL: URL, home: String) throws -> Int {
        guard let executable = plan.program.first else {
            throw NSError(domain: "LocalShare", code: 2, userInfo: [NSLocalizedDescriptionKey: "Команда туннеля пуста."])
        }
        let logHandle = try prepareLog(logURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(plan.program.dropFirst())
        process.environment = environment(home: home)
        process.standardOutput = logHandle
        process.standardError = logHandle
        return try start(process, label: label)
    }

    private static func prepareLog(_ logURL: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        // A direct job has no launchd descriptor holding the old inode, so
        // archiving and truncating in place is safe and keeps the evidence.
        LogRetention.archiveBeforeRestart(logURL)
        return try FileHandle(forWritingTo: logURL)
    }

    private static func start(_ process: Process, label: String) throws -> Int {
        try process.run()
        let registry = DirectJobRegistry.shared
        registry.register(process, label: label)
        process.terminationHandler = { finished in
            registry.unregister(finished, label: label)
        }
        return Int(process.processIdentifier)
    }
}
