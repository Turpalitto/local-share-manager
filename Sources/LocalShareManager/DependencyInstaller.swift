import Foundation

struct DependencyInstallResult: Sendable {
    let exitCode: Int32?
    let errorMessage: String?
}

/// Runs dependency installation away from the main actor. Package-manager
/// arguments are validated and passed as positional shell arguments; persisted
/// project data is never interpolated into the shell program.
enum DependencyInstaller {
    static func install(packageManager: String, projectPath: String, logPath: String, home: String) async -> DependencyInstallResult {
        guard let arguments = PackageManagerCommand.installArguments(for: packageManager) else {
            return DependencyInstallResult(exitCode: nil, errorMessage: "Неподдерживаемый менеджер пакетов: \(packageManager)")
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

                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    process.arguments = ["-lc", "exec \"$1\" \"$2\"", "local-share-manager"] + arguments
                    process.currentDirectoryURL = URL(fileURLWithPath: projectPath, isDirectory: true)
                    process.environment = [
                        "HOME": home,
                        "PATH": "\(home)/.local/bin:\(home)/.local/share/pnpm:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                    ]
                    process.standardOutput = logHandle
                    process.standardError = logHandle
                    try process.run()
                    process.waitUntilExit()
                    continuation.resume(returning: DependencyInstallResult(exitCode: process.terminationStatus, errorMessage: nil))
                } catch {
                    continuation.resume(returning: DependencyInstallResult(exitCode: nil, errorMessage: error.localizedDescription))
                }
            }
        }
    }
}
