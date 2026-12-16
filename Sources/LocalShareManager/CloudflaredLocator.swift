import Foundation

/// Finds the `cloudflared` executable without assuming one installation
/// method. Homebrew installs to `/opt/homebrew/bin` on Apple Silicon and
/// `/usr/local/bin` on Intel, while the app used to look only in
/// `~/.local/bin` — so `brew install cloudflared` followed by the app's own
/// advice still left the Internet block unusable.
enum CloudflaredLocator {
    static let executableName = "cloudflared"

    /// Ordered candidate paths: explicit override first, then a bundled copy,
    /// the historical `~/.local/bin`, the usual Homebrew/MacPorts prefixes and
    /// every `PATH` entry. Duplicates are removed while keeping order.
    static func candidates(
        home: String,
        environment: [String: String],
        bundled: [String] = []
    ) -> [String] {
        var result: [String] = []
        func add(_ path: String) {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !result.contains(trimmed) else { return }
            result.append(trimmed)
        }
        if let override = environment["LOCALSHARE_CLOUDFLARED"] { add(override) }
        bundled.forEach(add)
        add("\(home)/.local/bin/\(executableName)")
        add("/opt/homebrew/bin/\(executableName)")
        add("/usr/local/bin/\(executableName)")
        add("/opt/local/bin/\(executableName)")
        add("/usr/bin/\(executableName)")
        if let path = environment["PATH"] {
            for directory in path.split(separator: ":") where !directory.isEmpty {
                add("\(directory)/\(executableName)")
            }
        }
        return result
    }

    /// First candidate that exists and is executable, or nil when cloudflared
    /// is not installed anywhere the app can see.
    static func locate(
        home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundled: [String] = [],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidates(home: home, environment: environment, bundled: bundled).first(where: isExecutable)
    }

    /// The path the UI and LaunchAgents should use. When cloudflared is not
    /// installed the historical default is returned so error messages and
    /// file checks stay stable.
    static let defaultInstallPath = "\(NSHomeDirectory())/.local/bin/\(executableName)"
}
