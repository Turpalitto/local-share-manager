import Darwin
import Foundation

struct DependencyInstallResult: Sendable {
    let exitCode: Int32?
    let errorMessage: String?
    let cancelled: Bool
}

/// Handle that lets Stop terminate an in-flight dependency install instead of
/// only suppressing the server start that would follow it.
final class DependencyInstallControl: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Called right after `Process.run()`. A cancel that arrived earlier wins.
    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled { Self.terminate(process) }
    }

    func detach() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if let running { Self.terminate(running) }
    }

    /// SIGTERM first, SIGKILL if the installer ignores it. npm/pnpm/yarn run in
    /// their own node process, so terminating it stops the install.
    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}

/// Runs a shell command in the project folder with its output captured in a
/// log file, away from the main actor. Shared by dependency installation and
/// the production build, which differ only in the shell arguments they pass:
/// both truncate the same way, need the same launchd-like environment, and
/// hand the running `Process` to the same cancellation handle.
enum LoggedProcessRunner {
    static func run(
        shellArguments: [String],
        preamble: String? = nil,
        projectPath: String,
        logPath: String,
        home: String,
        control: DependencyInstallControl? = nil
    ) async -> DependencyInstallResult {
        if control?.isCancelled == true {
            return DependencyInstallResult(exitCode: nil, errorMessage: nil, cancelled: true)
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<DependencyInstallResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let logURL = URL(fileURLWithPath: logPath)
                do {
                    try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !FileManager.default.fileExists(atPath: logURL.path) {
                        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
                    }
                    let logHandle = try FileHandle(forWritingTo: logURL)
                    defer { try? logHandle.close() }
                    try logHandle.truncate(atOffset: 0)
                    if let preamble { logHandle.write(Data(preamble.utf8)) }

                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    process.arguments = shellArguments
                    process.currentDirectoryURL = URL(fileURLWithPath: projectPath, isDirectory: true)
                    process.environment = [
                        "HOME": home,
                        "PATH": "\(home)/.local/bin:\(home)/.local/share/pnpm:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                    ]
                    process.standardOutput = logHandle
                    process.standardError = logHandle
                    try process.run()
                    control?.attach(process)
                    process.waitUntilExit()
                    control?.detach()
                    let cancelled = control?.isCancelled ?? false
                    continuation.resume(returning: DependencyInstallResult(exitCode: process.terminationStatus, errorMessage: nil, cancelled: cancelled))
                } catch {
                    control?.detach()
                    continuation.resume(returning: DependencyInstallResult(exitCode: nil, errorMessage: error.localizedDescription, cancelled: control?.isCancelled ?? false))
                }
            }
        }
    }
}

/// Runs dependency installation away from the main actor. Package-manager
/// arguments are validated and passed as positional shell arguments; persisted
/// project data is never interpolated into the shell program.
enum DependencyInstaller {
    static func install(
        packageManager: String,
        projectPath: String,
        logPath: String,
        home: String,
        control: DependencyInstallControl? = nil
    ) async -> DependencyInstallResult {
        guard let arguments = PackageManagerCommand.installArguments(for: packageManager) else {
            return DependencyInstallResult(exitCode: nil, errorMessage: "Неподдерживаемый менеджер пакетов: \(packageManager)", cancelled: false)
        }
        // The package-manager name comes from persisted project data, so it is
        // bound positionally instead of being interpolated into the program.
        return await LoggedProcessRunner.run(
            shellArguments: ["-lc", "exec \"$1\" \"$2\"", "local-share-manager"] + arguments,
            projectPath: projectPath,
            logPath: logPath,
            home: home,
            control: control
        )
    }
}
