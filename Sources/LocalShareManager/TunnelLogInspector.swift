import Foundation

/// A PID alone can be recycled. Start time scopes persisted state to one
/// cloudflared invocation, including across app relaunches.
struct TunnelProcessIdentity: Codable, Equatable, Sendable {
    let pid: Int
    let startedAt: Date
}

struct TunnelSnapshot: Codable, Equatable, Sendable {
    let process: TunnelProcessIdentity
    var health: TunnelHealth
    var fileID: UInt64?
    var offset: UInt64 = 0
    var partialLine = ""
}

struct TunnelLogObservation: Sendable {
    let health: TunnelHealth
    let snapshot: TunnelSnapshot?
    let retryAfterSeconds: Int?
}

/// Reads new log records with bounded memory and keeps the classified endpoint
/// outside the log. Truncation/rotation cannot erase a ready or dead state.
enum TunnelLogInspector {
    static func observe(log: URL, stateFile: URL, process: TunnelProcessIdentity?, loaded: Bool, cached: TunnelSnapshot? = nil) -> TunnelLogObservation {
        guard let process else {
            return TunnelLogObservation(health: loaded ? .starting : .inactive, snapshot: nil, retryAfterSeconds: nil)
        }
        let saved = cached ?? (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(TunnelSnapshot.self, from: $0) }
        var snapshot = saved?.process == process ? saved! : TunnelSnapshot(process: process, health: .starting)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: log.path),
              let file = try? FileHandle(forReadingFrom: log) else {
            return TunnelLogObservation(health: snapshot.health, snapshot: snapshot, retryAfterSeconds: nil)
        }
        defer { try? file.close() }
        let fileID = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        if snapshot.fileID != fileID || size < snapshot.offset {
            snapshot.offset = 0
            snapshot.partialLine = ""
        }
        snapshot.fileID = fileID
        try? file.seek(toOffset: snapshot.offset)
        let dateFormatter = ISO8601DateFormatter()
        let fractionalDateFormatter = ISO8601DateFormatter()
        fractionalDateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var retryAfter: Int?
        while let data = try? file.read(upToCount: 65_536), !data.isEmpty {
            snapshot.offset += UInt64(data.count)
            let text = snapshot.partialLine + String(decoding: data, as: UTF8.self)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            snapshot.partialLine = String(String(lines.last ?? "").suffix(8192))
            for line in lines.dropLast() {
                let lower = line.lowercased()
                guard lower.contains("trycloudflare.com") || lower.contains("tunnel not found")
                    || lower.contains("failed to request quick tunnel") || lower.contains("failed to read quick-tunnel response")
                    || lower.contains("context deadline exceeded") || lower.contains("429") || lower.contains("no such host") else { continue }
                // An autostart/KeepAlive relaunch can append to the old log.
                // Never adopt a URL or error from the previous invocation.
                guard let token = line.split(whereSeparator: \.isWhitespace).first,
                      let timestamp = dateFormatter.date(from: String(token)) ?? fractionalDateFormatter.date(from: String(token)),
                      timestamp.timeIntervalSince1970 >= floor(process.startedAt.timeIntervalSince1970) else { continue }
                let health = TunnelInspector.health(log: String(line), processRunning: true, loaded: true)
                switch health {
                case .ready, .dead: snapshot.health = health
                case .failed:
                    // Connection retries do not revoke an already provisioned
                    // URL. HTTP checks decide reachability; only a terminal
                    // "Tunnel not found" event invalidates the endpoint.
                    switch snapshot.health {
                    case .inactive, .starting, .failed: snapshot.health = health
                    case .ready, .dead: break
                    }
                case .inactive, .starting: break
                }
                if case .failed(let message) = health, message.contains("ограничил") {
                    retryAfter = LogParser.retryAfterSeconds(in: String(line)) ?? 600
                }
            }
        }
        return TunnelLogObservation(health: snapshot.health, snapshot: snapshot, retryAfterSeconds: retryAfter)
    }

}
