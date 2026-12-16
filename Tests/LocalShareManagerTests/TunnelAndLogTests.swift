import XCTest
@testable import LocalShareManager

final class TunnelInspectorTests: XCTestCase {
    private let healthy = """
    2026-10-19T15:00:00Z INF Registered tunnel connection connIndex=0
    2026-10-19T15:00:00Z INF https://demo-tunnel-endpoint.trycloudflare.com
    """

    func testReadyWhenURLIsPresent() {
        XCTAssertEqual(
            TunnelInspector.health(log: healthy, processRunning: true, loaded: true),
            .ready("https://demo-tunnel-endpoint.trycloudflare.com")
        )
    }

    func testInactiveWhenNeitherLoadedNorRunning() {
        XCTAssertEqual(TunnelInspector.health(log: healthy, processRunning: false, loaded: false), .inactive)
    }

    func testStartingBeforeTheURLIsPrinted() {
        XCTAssertEqual(
            TunnelInspector.health(log: "INF Requesting new quick Tunnel", processRunning: true, loaded: true),
            .starting
        )
    }

    func testDeadTunnelIsDetectedEvenThoughTheProcessIsAlive() {
        // Regression: the app showed a live pid as "online" while cloudflared
        // looped on a tunnel Cloudflare had already deleted.
        let log = healthy + """

        2026-10-19T15:17:41Z ERR Register tunnel error from server side error="Unauthorized: Tunnel not found" connIndex=0
        2026-10-19T15:17:41Z INF Retrying connection in up to 1m4s
        """
        let health = TunnelInspector.health(log: log, processRunning: true, loaded: true)
        XCTAssertEqual(health, .dead(TunnelInspector.deadMessage))
        XCTAssertNil(health.publicURL)
    }

    func testDeadWithoutAnyURL() {
        let log = #"ERR failed to serve incoming request error="Unauthorized: Tunnel not found""#
        XCTAssertTrue(TunnelInspector.isTerminated(log.lowercased()))
    }

    func testRecoveredTunnelIsNotReportedAsDead() {
        // A URL printed after the error means cloudflared re-registered.
        let log = """
        ERR Register tunnel error from server side error="Unauthorized: Tunnel not found"
        INF https://recovered-name-here.trycloudflare.com
        """
        XCTAssertEqual(
            TunnelInspector.health(log: log, processRunning: true, loaded: true),
            .ready("https://recovered-name-here.trycloudflare.com")
        )
    }

    func testRateLimitIsReportedAsFailureNotDeath() {
        let log = "ERR failed to request quick Tunnel: 429 Too Many Requests"
        guard case .failed(let message) = TunnelInspector.health(log: log, processRunning: true, loaded: true) else {
            return XCTFail("Expected a failure state")
        }
        XCTAssertTrue(message.contains("ограничил"), message)
    }

    // MARK: retry-after

    func testRetryAfterSecondsAreParsed() {
        XCTAssertEqual(LogParser.retryAfterSeconds(in: "429 Too Many Requests retry-after: 2011"), 2011)
        XCTAssertEqual(LogParser.retryAfterSeconds(in: "Retry-After=90"), 90)
    }

    func testRetryAfterRejectsUnreasonableValues() {
        XCTAssertNil(LogParser.retryAfterSeconds(in: "retry-after: 0"))
        XCTAssertNil(LogParser.retryAfterSeconds(in: "no header here"))
    }
}

final class TunnelLogInspectorTests: XCTestCase {
    private func withLog(_ body: (URL, URL, TunnelProcessIdentity) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-tunnel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory.appendingPathComponent("tunnel.log"), directory.appendingPathComponent("tunnel.json"), TunnelProcessIdentity(pid: 100, startedAt: Date(timeIntervalSince1970: 1_792_497_600)))
    }

    func testEndpointSurvivesTailGrowthRotationAndAppRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-endpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("tunnel.log")
        let state = directory.appendingPathComponent("tunnel.json")
        let process = TunnelProcessIdentity(pid: 100, startedAt: Date(timeIntervalSince1970: 1_792_497_600))
        let url = "https://lasting-endpoint-here.trycloudflare.com"
        let text = "2026-10-20T12:00:01Z INF \(url)\n" + String(repeating: "2026-10-20T12:01:00Z INF Registered tunnel connection\n", count: 3000)
        try Data(text.utf8).write(to: log)

        let first = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true)
        XCTAssertEqual(first.health, .ready(url))
        try JSONEncoder().encode(XCTUnwrap(first.snapshot)).write(to: state)
        XCTAssertTrue(LogRetention.rotateIfNeeded(log, maxBytes: 1024, keepBytes: 512))

        // No in-memory cache is provided: the next app instance restores the
        // endpoint from disk while the live log is empty.
        XCTAssertEqual(TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true).health, .ready(url))
    }

    func testTerminalErrorSurvivesLogClearingAndOnlyANewURLRecoversIt() throws {
        try withLog { log, state, process in
            try Data("2026-10-20T12:00:01Z INF https://active-endpoint-here.trycloudflare.com\n2026-10-20T12:00:02Z ERR Unauthorized: Tunnel not found\n".utf8).write(to: log)
            let failed = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true)
            XCTAssertEqual(failed.health, .dead(TunnelInspector.deadMessage))
            XCTAssertTrue(truncateFileInPlace(log))
            let cleared = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true, cached: failed.snapshot)
            XCTAssertEqual(cleared.health, failed.health)
            try Data("2026-10-20T12:01:00Z INF https://recovered-endpoint-here.trycloudflare.com\n".utf8).write(to: log)
            XCTAssertEqual(TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true, cached: cleared.snapshot).health, .ready("https://recovered-endpoint-here.trycloudflare.com"))
        }
    }

    func testNewProcessRejectsOldEndpointEvenWhenPIDIsReused() throws {
        try withLog { log, state, process in
            try Data("2026-10-20T12:00:01Z INF https://old-endpoint-here.trycloudflare.com\n".utf8).write(to: log)
            let old = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true)
            try JSONEncoder().encode(XCTUnwrap(old.snapshot)).write(to: state)
            let restarted = TunnelProcessIdentity(pid: process.pid, startedAt: process.startedAt.addingTimeInterval(60))
            XCTAssertEqual(TunnelLogInspector.observe(log: log, stateFile: state, process: restarted, loaded: true).health, .starting)
            XCTAssertEqual(TunnelLogInspector.observe(log: log, stateFile: state, process: nil, loaded: false).health, .inactive)
        }
    }

    func testPartialRecordIsConsumedOnceAfterItCompletes() throws {
        try withLog { log, state, process in
            try Data("2026-10-20T12:00:01Z ERR failed to request quick Tunnel: 429 retry-after: ".utf8).write(to: log)
            let partial = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true)
            XCTAssertNil(partial.retryAfterSeconds)
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("90\n".utf8))
            try handle.close()
            let complete = TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true, cached: partial.snapshot)
            XCTAssertEqual(complete.retryAfterSeconds, 90)
            XCTAssertNil(TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true, cached: complete.snapshot).retryAfterSeconds)
        }
    }

    func testTransientConnectionTimeoutDoesNotDiscardAnExistingEndpoint() throws {
        try withLog { log, state, process in
            try Data("2026-10-20T12:00:01Z INF https://active-endpoint-here.trycloudflare.com\n2026-10-20T12:01:00Z ERR connection error: context deadline exceeded\n2026-10-20T12:01:01Z INF Registered tunnel connection\n".utf8).write(to: log)
            XCTAssertEqual(TunnelLogInspector.observe(log: log, stateFile: state, process: process, loaded: true).health, .ready("https://active-endpoint-here.trycloudflare.com"))
        }
    }
}

final class LogRetentionTests: XCTestCase {
    func testShouldRotateOnlyAboveTheLimit() {
        XCTAssertFalse(LogRetention.shouldRotate(size: 1024, maxBytes: 1024))
        XCTAssertTrue(LogRetention.shouldRotate(size: 1025, maxBytes: 1024))
        XCTAssertFalse(LogRetention.shouldRotate(size: 10, maxBytes: 0))
    }

    func testRotationArchivesTheTailAndEmptiesTheLiveFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-rotate-\(UUID().uuidString).log")
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: archive)
        }
        try Data(repeating: 0x41, count: 4096).write(to: file)

        XCTAssertTrue(LogRetention.rotateIfNeeded(file, maxBytes: 1024, keepBytes: 512))
        XCTAssertEqual(readTail(of: file), "")
        let archived = try XCTUnwrap(try? Data(contentsOf: archive))
        XCTAssertEqual(archived.count, 512)
    }

    func testRotationKeepsTheOpenDescriptorUsable() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-rotate-fd-\(UUID().uuidString).log")
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: archive)
        }
        try Data(repeating: 0x42, count: 4096).write(to: file)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }

        XCTAssertTrue(LogRetention.rotateIfNeeded(file, maxBytes: 1024, keepBytes: 256))
        // launchd keeps its O_APPEND descriptor: appending still reaches the
        // same inode instead of a replaced file.
        try writer.seekToEnd()
        try writer.write(contentsOf: Data("after-rotation".utf8))
        XCTAssertTrue(readTail(of: file).contains("after-rotation"))
    }

    func testSmallLogIsNotRotated() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-small-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("tiny".utf8).write(to: file)
        XCTAssertFalse(LogRetention.rotateIfNeeded(file, maxBytes: 1024))
        XCTAssertEqual(readTail(of: file), "tiny")
    }

    func testRestartArchivesTheFailedAttemptBeforeEmptyingTheLog() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-restart-\(UUID().uuidString).log")
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: archive)
        }
        try Data("Unauthorized: Tunnel not found".utf8).write(to: file)

        XCTAssertTrue(LogRetention.archiveBeforeRestart(file, keepBytes: 512))
        XCTAssertEqual(readTail(of: file), "")
        let archived = try XCTUnwrap(try? String(contentsOf: archive, encoding: .utf8))
        XCTAssertTrue(archived.contains("Tunnel not found"), archived)
    }

    func testRestartOnAnEmptyLogDoesNotCreateAnArchive() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-restart-empty-\(UUID().uuidString).log")
        let archive = file.deletingPathExtension().appendingPathExtension("previous.log")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: archive)
        }
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)

        _ = LogRetention.archiveBeforeRestart(file, keepBytes: 512)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }
}

final class BootstrapRetryTests: XCTestCase {
    func testRetriesTransientLaunchdTearDownError() {
        // launchd reports EIO while the booted-out job is still going away.
        XCTAssertTrue(BootstrapRetry.shouldRetry(status: 5, output: "Bootstrap failed: 5: Input/output error", attempt: 0))
        XCTAssertTrue(BootstrapRetry.shouldRetry(status: 5, output: "", attempt: 3))
    }

    func testRetriesAlreadyLoadedOutput() {
        XCTAssertTrue(BootstrapRetry.shouldRetry(status: 1, output: "service is already loaded", attempt: 0))
    }

    func testStopsAfterTheLastAttempt() {
        XCTAssertFalse(BootstrapRetry.shouldRetry(status: 5, output: "Input/output error", attempt: BootstrapRetry.maxAttempts - 1))
    }

    func testDoesNotRetryPermanentErrors() {
        XCTAssertFalse(BootstrapRetry.shouldRetry(status: 2, output: "No such file or directory", attempt: 0))
        XCTAssertFalse(BootstrapRetry.shouldRetry(status: 1, output: "Invalid property list", attempt: 0))
    }

    func testBackoffGrowsAndIsCapped() {
        XCTAssertLessThan(BootstrapRetry.delayMicroseconds(attempt: 0), BootstrapRetry.delayMicroseconds(attempt: 2))
        XCTAssertLessThanOrEqual(BootstrapRetry.delayMicroseconds(attempt: 99), 1_000_000)
    }
}

final class CloudflareCooldownTests: XCTestCase {
    func testExpiryRoundTrips() {
        let until = Date(timeIntervalSince1970: 1_800_000_000)
        let data = CloudflareCooldown.payload(until: until)
        XCTAssertEqual(CloudflareCooldown.expiry(in: data)?.timeIntervalSince1970, until.timeIntervalSince1970)
    }

    func testMalformedPayloadIsIgnored() {
        XCTAssertNil(CloudflareCooldown.expiry(in: Data("not json".utf8)))
        XCTAssertNil(CloudflareCooldown.expiry(in: nil))
        XCTAssertNil(CloudflareCooldown.expiry(in: Data(#"{"expiresAt":"soon"}"#.utf8)))
    }

    func testActiveOnlyWhileInTheFuture() {
        let now = Date()
        XCTAssertTrue(CloudflareCooldown.isActive(until: now.addingTimeInterval(60), now: now))
        XCTAssertFalse(CloudflareCooldown.isActive(until: now.addingTimeInterval(-1), now: now))
        XCTAssertFalse(CloudflareCooldown.isActive(until: nil, now: now))
    }
}

final class ProcessTreeTests: XCTestCase {
    func testDescendantsFollowTheParentChain() {
        let table = ProcessTree.parse("""
        100 1
        200 100
        300 200
        400 1
        """)
        XCTAssertEqual(ProcessTree.descendants(of: 100, in: table), [100, 200, 300])
        XCTAssertEqual(ProcessTree.descendants(of: 400, in: table), [400])
    }

    func testStaleChildPIDIsNotInTheAgentTree() {
        // The pid file outlived a crash and the PID was recycled by an
        // unrelated process: it must not be treated as the supervised server.
        let table = ProcessTree.parse("""
        100 1
        500 1
        """)
        XCTAssertFalse(ProcessTree.descendants(of: 100, in: table).contains(500))
    }

    func testGarbageLinesAreSkipped() {
        let table = ProcessTree.parse("""
        header
        12 notanumber
        34 56
        """)
        XCTAssertEqual(table[56], [34])
        XCTAssertEqual(table.count, 1)
    }
}

final class RedactionExtensionTests: XCTestCase {
    func testRedactsQueryStringCredentials() {
        let out = LogParser.redact("GET https://example.com/hook?token=abc123&user=1")
        XCTAssertFalse(out.contains("abc123"), out)
        XCTAssertTrue(out.contains("?token=[REDACTED]"), out)
    }

    func testRedactsBasicAuthInURL() {
        let out = LogParser.redact("fetching https://admin:hunter2@example.com/api")
        XCTAssertFalse(out.contains("hunter2"), out)
        XCTAssertFalse(out.contains("admin:"), out)
    }

    func testRedactsAWSKeyIdentifiers() {
        let out = LogParser.redact("key AKIAIOSFODNN7EXAMPLE used")
        XCTAssertFalse(out.contains("AKIAIOSFODNN7EXAMPLE"), out)
    }

    func testRedactsPrivateKeyBlocks() {
        let log = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEA
        -----END RSA PRIVATE KEY-----
        """
        let out = LogParser.redact(log)
        XCTAssertFalse(out.contains("MIIEowIBAAKCAQEA"), out)
        XCTAssertTrue(out.contains("[REDACTED PRIVATE KEY]"), out)
    }
}

final class ProjectCatalogTests: XCTestCase {
    func testKnownValuesAreOffered() {
        XCTAssertTrue(ProjectCatalog.frameworks.contains("Vite"))
        XCTAssertTrue(ProjectCatalog.packageManagers.contains("pnpm"))
    }

    func testUnknownDetectedValueStaysSelectable() {
        XCTAssertEqual(ProjectCatalog.frameworks(including: "Hugo").last, "Hugo")
        XCTAssertEqual(ProjectCatalog.packageManagers(including: "cargo").last, "cargo")
    }

    func testKnownValueIsNotDuplicated() {
        XCTAssertEqual(ProjectCatalog.frameworks(including: "Vite"), ProjectCatalog.frameworks)
    }
}
