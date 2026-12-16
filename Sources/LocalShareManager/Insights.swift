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
            return "Cloudflare временно ограничил запросы. Локальный проект работает; подождите несколько минут и нажмите «Запустить ссылку в интернете»."
        }
        return "Cloudflare не выдал ссылку. Локальный проект работает; проверьте интернет или нажмите «Запустить ссылку в интернете» ещё раз через несколько минут."
    }

    /// `Retry-After` hint (seconds) that cloudflared prints next to a 429.
    static func retryAfterSeconds(in log: String) -> Int? {
        guard let range = log.range(of: #"(?i)retry[-_ ]?after[^0-9]{0,10}(\d+)"#, options: .regularExpression) else { return nil }
        guard let seconds = log[range].split(whereSeparator: { !$0.isNumber }).last.flatMap({ Int($0) }) else { return nil }
        return (1...86_400).contains(seconds) ? seconds : nil
    }

    /// Redacts credentials from log text before it reaches the UI or clipboard.
    /// The key/value rule consumes the rest of the line so that
    /// `Authorization: Bearer <jwt>` cannot leak the token after the word
    /// `Bearer` has been replaced.
    static func redact(_ text: String) -> String {
        redactionRules.reduce(text) { value, rule in
            rule.regex.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: rule.template
            )
        }
    }

    /// Compiled once: `redact` runs on every log preview and error path.
    private static let redactionRules: [(regex: NSRegularExpression, template: String)] = {
        let rules: [(pattern: String, template: String)] = [
            // Match quoted JSON keys too. Consume the remainder of the line so
            // structured records cannot leak later fields after redaction.
            (#"(?i)(api[_-]?key|token|secret|password|authorization)["']?\s*[:=]\s*[^\r\n]*"#, "$1=[REDACTED]"),
            (#"(?i)(bearer\s+)[A-Za-z0-9._~+/-]+=*"#, "$1[REDACTED]"),
            (#"(sk-[A-Za-z0-9_-]{12,})"#, "[REDACTED]"),
            // Credentials carried in query strings: /hook?token=...&user=1
            (#"(?i)([?&](?:access_token|api[_-]?key|apikey|auth|key|password|secret|token)=)[^&\s"']+"#, "$1[REDACTED]"),
            // Basic auth embedded in a URL: https://user:pass@host
            (#"(https?://)[^/\s:@]+:[^/\s@]+@"#, "$1[REDACTED]@"),
            // AWS access key IDs and private key blocks.
            (#"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#, "[REDACTED]"),
            (#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, "[REDACTED PRIVATE KEY]")
        ]
        return rules.compactMap { rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { return nil }
            return (regex, rule.template)
        }
    }()

    /// Keeps only the newest `maxBytes` of UTF-8 text (leading partial
    /// sequences are replaced with U+FFFD by `String(decoding:)`).
    static func tail(of text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        return String(decoding: text.utf8.suffix(maxBytes), as: UTF8.self)
    }
}

/// Why a public health check failed, in words the user can act on. A 429 or a
/// 503 from the edge is temporary: telling the user to throw the link away
/// would be wrong advice for a rate limit or a brief edge outage.
enum PublicHealthMessage {
    /// `nil` status means the transport itself failed (DNS, timeout, refused).
    static func text(for status: Int?) -> String {
        guard let status else {
            return "Публичный сайт не отвечает. Проверьте интернет и повторите проверку ссылки."
        }
        switch status {
        case 429:
            return "Cloudflare временно ограничил запросы (HTTP 429). Ссылка в порядке — повторите проверку через минуту."
        case 503:
            return "Сайт временно недоступен (HTTP 503). Подождите минуту и повторите проверку."
        default:
            return "Публичный сайт вернул HTTP \(status). Проверьте ссылку повторно или создайте новую."
        }
    }
}

/// What a running (or previously running) cloudflared process is doing.
/// Quick Tunnels can die while the process stays alive: cloudflared then
/// retries `Tunnel not found` forever, so "pid exists" is not proof of health.
enum TunnelHealth: Codable, Equatable, Sendable {
    case inactive
    case starting
    case ready(String)
    case failed(String)
    case dead(String)

    var publicURL: String? { if case .ready(let url) = self { return url }; return nil }
    var message: String? {
        switch self {
        case .failed(let message), .dead(let message): return message
        default: return nil
        }
    }
}

enum TunnelInspector {
    static let deadMessage = "Cloudflare закрыл этот туннель (Tunnel not found). Ссылка больше не работает — нажмите «Запустить ссылку в интернете», чтобы создать новую."

    /// Classifies a tunnel from its log tail. A URL printed *after* the last
    /// terminal error means cloudflared recovered; an error after the URL (or
    /// no URL at all) means the public link is gone.
    static func health(log: String, processRunning: Bool, loaded: Bool) -> TunnelHealth {
        guard loaded || processRunning else { return .inactive }
        let lower = log.lowercased()
        if isTerminated(lower) { return .dead(deadMessage) }
        if let message = LogParser.tunnelFailureMessage(log) { return .failed(message) }
        if let url = LogParser.tunnelURL(in: log) { return .ready(url) }
        return .starting
    }

    /// cloudflared reports `Unauthorized: Tunnel not found` when Cloudflare has
    /// already reaped the ephemeral tunnel; the process keeps retrying forever.
    static func isTerminated(_ lowercasedLog: String) -> Bool {
        guard let errorRange = lastRange(of: ["tunnel not found"], in: lowercasedLog) else { return false }
        if let urlRange = lowercasedLog.range(of: "trycloudflare.com", options: .backwards),
           urlRange.lowerBound > errorRange.lowerBound { return false }
        return true
    }

    private static func lastRange(of needles: [String], in haystack: String) -> Range<String.Index>? {
        var best: Range<String.Index>?
        for needle in needles {
            guard let range = haystack.range(of: needle, options: .backwards) else { continue }
            if let current = best {
                if range.lowerBound > current.lowerBound { best = range }
            } else {
                best = range
            }
        }
        return best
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

/// Parent/child relationships parsed from `ps -axo pid=,ppid=`.
/// A stale pid file can name a recycled PID; callers must prove that PID is
/// still inside the supervised process tree before trusting its listeners.
enum ProcessTree {
    static func parse(_ output: String) -> [Int: [Int]] {
        var parents: [Int: [Int]] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, let pid = Int(fields[0]), let parentPID = Int(fields[1]) {
                parents[parentPID, default: []].append(pid)
            }
        }
        return parents
    }

    static func descendants(of root: Int, in parents: [Int: [Int]]) -> Set<Int> {
        var result: Set<Int> = [root]
        var queue = [root]
        var index = 0
        while index < queue.count {
            for child in parents[queue[index], default: []] where result.insert(child).inserted {
                queue.append(child)
            }
            index += 1
        }
        return result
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

/// Keeps LaunchAgent output files bounded. A crash-looping cloudflared wrote
/// 3.4 MB in a day; without a cap the log grows forever and every log read
/// gets slower. Rotation truncates in place so the descriptor launchd already
/// holds stays attached (launchd opens log files with O_APPEND).
enum LogRetention {
    /// 2 MB is already far more than a dev server needs to diagnose a failure;
    /// the crash-looping tunnel produced 3.4 MB in a single day.
    static let maxBytes = 2 * 1024 * 1024
    static let keepBytes = 512 * 1024

    static func shouldRotate(size: UInt64, maxBytes: Int = maxBytes) -> Bool {
        maxBytes > 0 && size > UInt64(maxBytes)
    }

    /// Archives the newest `keepBytes` next to the log and empties the live
    /// file. Returns true when a rotation happened.
    @discardableResult
    static func rotateIfNeeded(_ file: URL, maxBytes: Int = maxBytes, keepBytes: Int = keepBytes) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              shouldRotate(size: size, maxBytes: maxBytes) else { return false }
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        let tail = readTail(of: file, maxBytes: max(keepBytes, 1))
        if !tail.isEmpty { try? Data(tail.utf8).write(to: archive, options: .atomic) }
        return truncateFileInPlace(file)
    }

    /// Saves the tail of the previous attempt before a restart empties the log.
    /// The tunnel log used to be truncated to zero bytes *before* cloudflared
    /// was started, so a start that never spawned a process left no evidence
    /// at all — exactly the state the app was found in after a failed share.
    /// Truncation stays in place so a LaunchAgent descriptor stays attached.
    @discardableResult
    static func archiveBeforeRestart(_ file: URL, keepBytes: Int = keepBytes) -> Bool {
        let tail = readTail(of: file, maxBytes: max(keepBytes, 1))
        guard !tail.isEmpty else { return truncateFileInPlace(file) }
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        try? Data(tail.utf8).write(to: archive, options: .atomic)
        return truncateFileInPlace(file)
    }
}

/// Whether `launchctl bootstrap` should be retried.
///
/// launchd tears a booted-out job down asynchronously. Bootstrapping the same
/// label while the previous instance is still going away fails with
/// `Bootstrap failed: 5: Input/output error` — a transient condition that used
/// to surface as a share which archived the old URL, truncated the log and
/// then never ran cloudflared.
enum BootstrapRetry {
    static let maxAttempts = 6
    /// Backoff before the next attempt, capped so a share click cannot stall.
    static func delayMicroseconds(attempt: Int) -> UInt32 {
        let milliseconds = min(1_000, 100 * (attempt + 1))
        return UInt32(milliseconds * 1_000)
    }
    static func shouldRetry(status: Int32, output: String, attempt: Int) -> Bool {
        guard attempt < maxAttempts - 1 else { return false }
        if status == 5 { return true }
        let lower = output.lowercased()
        return lower.contains("input/output error")
            || lower.contains("bootstrap failed: 5")
            || lower.contains("already loaded")
            || lower.contains("service is already loaded")
    }
}

/// Persisted 429 cooldown. Reading it on every SwiftUI body evaluation was a
/// synchronous disk read per render, so the store caches the expiry instead.
enum CloudflareCooldown {
    static func expiry(in data: Data?) -> Date? {
        guard let data,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = value["expiresAt"] as? Double,
              timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    static func isActive(until date: Date?, now: Date = Date()) -> Bool {
        guard let date else { return false }
        return date > now
    }

    static func payload(until date: Date) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["expiresAt": date.timeIntervalSince1970])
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
