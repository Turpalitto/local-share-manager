import Foundation

/// Stores named-tunnel tokens outside `projects.json` in a user-only file
/// (`0600`) under Application Support. A Keychain item would prompt for
/// access after every ad-hoc rebuild, because the app is not Developer ID
/// signed; the LaunchAgent plist that carries the token is `0600` as well.
protocol TunnelTokenStoring: AnyObject {
    func token(for projectID: String) -> String?
    func setToken(_ token: String?, for projectID: String)
}

final class FileTunnelTokenStore: TunnelTokenStoring {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL = LocalSharePaths.states.appendingPathComponent("tunnel-tokens.json")) {
        self.fileURL = fileURL
    }

    func token(for projectID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()[projectID]
    }

    func setToken(_ token: String?, for projectID: String) {
        lock.lock()
        defer { lock.unlock() }
        var values = loadUnlocked()
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { values.removeValue(forKey: projectID) } else { values[projectID] = trimmed }
        saveUnlocked(values)
    }

    private func loadUnlocked() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return values
    }

    private func saveUnlocked(_ values: [String: String]) {
        guard !values.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(values) else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // Storage failure is surfaced by the share preflight: the token
            // will be missing on the next read.
        }
    }
}

/// Test double: keeps tokens in memory so unit tests never touch the disk.
final class InMemoryTunnelTokenStore: TunnelTokenStoring {
    private var tokens: [String: String] = [:]
    func token(for projectID: String) -> String? { tokens[projectID] }
    func setToken(_ token: String?, for projectID: String) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tokens[projectID] = trimmed.isEmpty ? nil : trimmed
    }
}
