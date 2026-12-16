import XCTest
@testable import LocalShareManager

final class LogParserTests: XCTestCase {
    // MARK: occupiedPort

    func testNodeEADDRINUSEParsesPort() {
        let log = """
        Error: listen EADDRINUSE: address already in use 0.0.0.0:5000
            at Server.setupListenHandle [as _listen2] (node:net:2167:16)
        {
          code: 'EADDRINUSE',
          errno: -48,
          port: 5000
        }
        """
        XCTAssertEqual(LogParser.occupiedPort(in: log), 5000)
    }

    func testWindowsStyleBindMessageParsesPort() {
        let log = "Error: bind EADDRINUSE 0.0.0.0:3000"
        XCTAssertEqual(LogParser.occupiedPort(in: log), 3000)
    }

    func testUvicornTupleMessageParsesPort() {
        let log = "OSError: [Errno 48] error while attempting to bind on address ('0.0.0.0', 8080) returned error address already in use"
        XCTAssertEqual(LogParser.occupiedPort(in: log), 8080)
    }

    func testCleanLogReturnsNil() {
        let log = "VITE v7.3.6  ready in 467 ms"
        XCTAssertNil(LogParser.occupiedPort(in: log))
    }

    func testOccupiedPortRejectsValuesOutsideTCPRange() {
        XCTAssertNil(LogParser.occupiedPort(in: "listen EADDRINUSE: address already in use 0.0.0.0:0"))
        XCTAssertNil(LogParser.occupiedPort(in: "listen EADDRINUSE: address already in use 0.0.0.0:99999"))
    }

    // MARK: hasAddressConflict

    func testConflictDetectedWithoutPort() {
        XCTAssertTrue(LogParser.hasAddressConflict("OSError: [Errno 48] Address already in use"))
        XCTAssertTrue(LogParser.hasAddressConflict("listen EADDRINUSE: address already in use"))
        XCTAssertFalse(LogParser.hasAddressConflict("Server started on port 5173"))
    }

    // MARK: tunnelURL

    func testTunnelURLExtractedFromCloudflaredLog() {
        let log = """
        2026-09-26T20:00:00Z INF +--------------------------+--------------------------+--------+
        2026-09-26T20:00:01Z INF https://demo-tunnel-endpoint.trycloudflare.com
        """
        XCTAssertEqual(LogParser.tunnelURL(in: log), "https://demo-tunnel-endpoint.trycloudflare.com")
    }

    func testTunnelURLTakesLastMatch() {
        let log = "old https://aaaaaaaaaaaa-old.trycloudflare.com\nnew https://bbbbbbbbbbbb-new.trycloudflare.com"
        XCTAssertEqual(LogParser.tunnelURL(in: log), "https://bbbbbbbbbbbb-new.trycloudflare.com")
    }

    func testTunnelURLRejectsNonTunnelDomains() {
        XCTAssertNil(LogParser.tunnelURL(in: "https://example.com"))
        // Subdomain shorter than 8 chars must not match.
        XCTAssertNil(LogParser.tunnelURL(in: "https://short.trycloudflare.com"))
    }

    // MARK: tunnelFailureMessage

    func testCooldownMessageFor429() {
        let message = LogParser.tunnelFailureMessage("failed to request quick tunnel: 429 Too Many Requests")
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("ограничил"), message!)
    }

    func testGenericMessageForNetworkFailure() {
        let message = LogParser.tunnelFailureMessage("failed to request quick tunnel: no such host")
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("не выдал ссылку"), message!)
    }

    func testNoMessageForHealthyTunnel() {
        XCTAssertNil(LogParser.tunnelFailureMessage("INF https://foo-bar-baz-qux.trycloudflare.com"))
    }

    func testFailureMessageIsCaseInsensitive() {
        XCTAssertNotNil(LogParser.tunnelFailureMessage("Failed To Request Quick Tunnel"))
    }

    // MARK: redact

    func testRedactsTokenAssignments() {
        let out = LogParser.redact("api_key=sk-123 token: abc123 password=hunter2")
        XCTAssertFalse(out.contains("sk-123"))
        XCTAssertFalse(out.contains("abc123"))
        XCTAssertFalse(out.contains("hunter2"))
    }

    func testRedactsBearerTokensWithoutLeakingTail() {
        // Regression: the old rule replaced only "Bearer xyz" leaving the JWT tail.
        let out = LogParser.redact("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload")
        XCTAssertFalse(out.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(out.contains("payload"))
        XCTAssertTrue(out.contains("Authorization"), out)
    }

    func testRedactsQuotedJSONCredentialKeysAndRestOfLine() {
        let log = #"{"token":"json-secret-value","status":"healthy"}"#
        let out = LogParser.redact(log)
        XCTAssertFalse(out.contains("json-secret-value"), out)
        XCTAssertFalse(out.contains("healthy"), out)
        XCTAssertTrue(out.contains("[REDACTED]"), out)
    }

    func testRedactsStandaloneSkKeys() {
        let out = LogParser.redact("connecting with sk-abcdef1234567890abcdef")
        XCTAssertFalse(out.contains("sk-abcdef1234567890abcdef"))
    }

    func testRedactKeepsOrdinaryLines() {
        let line = "GET /index.html 200 14ms"
        XCTAssertEqual(LogParser.redact(line), line)
    }

    func testRedactDoesNotDuplicatePrefixes() {
        let out = LogParser.redact("secret: topsecretvalue")
        XCTAssertEqual(out.components(separatedBy: "secret=").count, 2, out)
    }

    // MARK: tail

    func testTailKeepsShortText() {
        XCTAssertEqual(LogParser.tail(of: "hello", maxBytes: 100), "hello")
    }

    func testTailTruncatesLongText() {
        let text = String(repeating: "a", count: 500) + "END"
        let tail = LogParser.tail(of: text, maxBytes: 10)
        XCTAssertEqual(tail, "aaaaaaaEND")
    }

    func testTailLimitCountsUTF8BytesRatherThanCharacters() {
        let text = String(repeating: "я", count: 10)
        XCTAssertEqual(LogParser.tail(of: text, maxBytes: 4), "яя")
    }

    func testTailRejectsNonpositiveByteLimit() {
        XCTAssertEqual(LogParser.tail(of: "content", maxBytes: 0), "")
        XCTAssertEqual(LogParser.tail(of: "content", maxBytes: -1), "")
    }

    func testReadTailRejectsNonpositiveByteLimit() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("content".utf8).write(to: file)
        XCTAssertEqual(readTail(of: file, maxBytes: 0), "")
        XCTAssertEqual(readTail(of: file, maxBytes: -1), "")
    }

    func testTruncateLogPreservesExistingFileDescriptor() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("old log".utf8).write(to: file)
        let openReader = try FileHandle(forReadingFrom: file)
        defer { try? openReader.close() }

        XCTAssertTrue(truncateFileInPlace(file))
        XCTAssertEqual(try openReader.seekToEnd(), 0)
        XCTAssertEqual(readTail(of: file), "")
    }
}

final class PublicHealthMessageTests: XCTestCase {
    func testTransportFailureAsksToCheckTheConnection() {
        let text = PublicHealthMessage.text(for: nil)
        XCTAssertTrue(text.contains("не отвечает"))
        XCTAssertFalse(text.contains("HTTP"))
    }

    /// A rate limit or a brief edge outage is temporary: the user must not be
    /// told to throw a working link away.
    func testTemporaryEdgeFailuresDoNotSuggestRecreatingTheLink() {
        for status in [429, 503] {
            let text = PublicHealthMessage.text(for: status)
            XCTAssertTrue(text.contains("\(status)"), "status \(status) should stay visible")
            XCTAssertTrue(text.contains("повторите проверку"), "status \(status) should offer a retry")
            XCTAssertFalse(text.contains("создайте новую"), "status \(status) must not push recreation")
        }
    }

    func testOtherFailuresReportTheStatusCodeAndBothActions() {
        let text = PublicHealthMessage.text(for: 404)
        XCTAssertTrue(text.contains("HTTP 404"))
        XCTAssertTrue(text.contains("повторно"))
        XCTAssertTrue(text.contains("создайте новую"))
    }
}
