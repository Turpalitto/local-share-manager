import Foundation

/// Pure, side-effect-free parsing helpers for launchd logs and persisted
/// project data. Kept out of `ProjectStore` so tests can cover them without
/// touching launchd, the network, or the user's home directory.
enum LogParser {
    /// Port from a bind-conflict message, if the message contains one.
    /// Handles Node (`listen EADDRINUSE: address already in use 0.0.0.0:5000`),
    /// uvicorn/gunicorn (`bind on address ('0.0.0.0', 8000)`) and the
    /// Windows-style `bind EADDRINUSE 0.0.0.0:8000`.
    static func occupiedPort(in log: String) -> Int? {
        let patterns = [
            #"eaddrinuse:\s*address already in use\s+\S+:(\d+)"#,
            #"bind eaddrinuse\s+\S+:(\d+)"#,
            #"bind on address \([^,]*,\s*(\d+)\)"#
        ]
        for pattern in patterns {
            guard let range = log.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
            if let port = log[range].split(whereSeparator: { !$0.isNumber }).compactMap({ Int($0) }).last,
               (1...65535).contains(port) { return port }
        }
        return nil
    }

    /// True when the log shows a bind conflict even if no port is embedded
    /// in the message (e.g. Python's bare `[Errno 48] Address already in use`).
    static func hasAddressConflict(_ log: String) -> Bool {
        log.range(of: #"eaddrinuse|address already in use|errno 48"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Last Quick Tunnel URL printed by cloudflared, if any.
    static func tunnelURL(in log: String) -> String? {
        log.matches(of: #/https:\/\/[a-zA-Z0-9-]{8,}\.trycloudflare\.com/#).last.map { String(log[$0.range]) }
    }

    /// User-facing message when cloudflared failed to provision a URL.
    static func tunnelFailureMessage(_ rawLog: String) -> String? {
        let log = rawLog.lowercased()
        guard log.contains("failed to request quick tunnel")
            || log.contains("failed to read quick-tunnel response")
            || log.contains("context deadline exceeded")
            || log.contains("429")
            || log.contains("no such host") else { return nil }
        if log.contains("429") || log.contains("too many requests") {
            return "Cloudflare временно ограничил запросы. Локальный проект работает; подождите несколько минут и нажмите Start & Share."
        }
        return "Cloudflare не выдал ссылку. Локальный проект работает; проверьте интернет или нажмите Start & Share ещё раз через несколько минут."
    }

    /// Redacts credentials from log text before it reaches the UI or clipboard.
    /// The key/value rule consumes the rest of the line so that
    /// `Authorization: Bearer <jwt>` cannot leak the token after the word
    /// `Bearer` has been replaced.
    static func redact(_ text: String) -> String {
        let rules: [(pattern: String, template: String)] = [
            // Match quoted JSON keys too. Consume the remainder of the line so
            // structured records cannot leak later fields after redaction.
            (#"(?i)(api[_-]?key|token|secret|password|authorization)["']?\s*[:=]\s*[^\r\n]*"#, "$1=[REDACTED]"),
            (#"(?i)(bearer\s+)[A-Za-z0-9._~+/-]+=*"#, "$1[REDACTED]"),
            (#"(sk-[A-Za-z0-9_-]{12,})"#, "[REDACTED]")
        ]
        return rules.reduce(text) { value, rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { return value }
            return regex.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: rule.template)
        }
    }

    /// Keeps only the newest `maxBytes` of UTF-8 text (leading partial
    /// sequences are replaced with U+FFFD by `String(decoding:)`).
    static func tail(of text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        return String(decoding: text.utf8.suffix(maxBytes), as: UTF8.self)
    }
}

enum ProjectPathMatcher {
    /// Matches a working directory only when it is the project directory or a
    /// true descendant. A raw string-prefix test would confuse `/app` with `/app-old`.
    static func isSameOrDescendant(_ candidatePath: String, of projectPath: String) -> Bool {
        guard candidatePath.hasPrefix("/"), projectPath.hasPrefix("/") else { return false }
        let standardizedProject = URL(fileURLWithPath: projectPath).standardizedFileURL.path
        let project = standardizedProject.count > 1 && standardizedProject.hasSuffix("/")
            ? String(standardizedProject.dropLast())
            : standardizedProject
        let candidate = URL(fileURLWithPath: candidatePath).standardizedFileURL.path
        let prefix = project == "/" ? "/" : project + "/"
        return candidate == project || candidate.hasPrefix(prefix)
    }

    /// `lsof -F` emits the path as an `n...` field. Parse that field rather
    /// than searching the whole output for a project-path substring.
    static func lsofOutput(_ output: String, belongsToProjectAt projectPath: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { field in
            guard field.first == "n" else { return false }
            return isSameOrDescendant(String(field.dropFirst()), of: projectPath)
        }
    }
}

enum ProjectStorage {
    /// Decodes projects one entry at a time so a single corrupt record cannot
    /// wipe the whole list. Returns an empty array for non-array payloads.
    static func decodeProjects(from data: Data) -> [Project] {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        let decoder = JSONDecoder()
        return array.compactMap { element in
            guard JSONSerialization.isValidJSONObject(element),
                  let single = try? JSONSerialization.data(withJSONObject: element) else { return nil }
            return try? decoder.decode(Project.self, from: single)
        }
    }
}

/// Truncates an existing log without replacing its inode so LaunchAgent file
/// descriptors continue writing to the same path after the user clears it.
@discardableResult
func truncateFileInPlace(_ file: URL) -> Bool {
    if !FileManager.default.fileExists(atPath: file.path) {
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
    }
    guard let handle = try? FileHandle(forWritingTo: file) else { return false }
    defer { try? handle.close() }
    do {
        try handle.truncate(atOffset: 0)
        return true
    } catch {
        return false
    }
}

/// Reads at most `maxBytes` from the end of a log file without loading
/// crash-looped logs (which grow without bound) fully into memory.
func readTail(of file: URL, maxBytes: Int = 131_072) -> String {
    guard maxBytes > 0 else { return "" }
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    guard size > 0 else { return "" }
    let length = min(size, UInt64(maxBytes))
    do {
        try handle.seek(toOffset: size - length)
        if let data = try handle.read(upToCount: Int(length)) {
            return String(decoding: data, as: UTF8.self)
        }
    } catch {
        return ""
    }
    return ""
}
