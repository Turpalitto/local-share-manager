import XCTest
import Darwin
@testable import LocalShareManager

/// Minimal HTTP server for probe tests: it declares a huge `Content-Length`
/// and sends only a 4 KB prefix of the body, so a probe that waited for the
/// payload would time out instead of reporting the status code.
private final class HeaderOnlyServer: @unchecked Sendable {
    private let socket: Int32
    private let port: Int
    private let queue = DispatchQueue(label: "http-probe-test-server")
    private let statusLine: String

    init(statusLine: String) throws {
        self.statusLine = statusLine
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "probe-test", code: 1) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "probe-test", code: 2)
        }

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        socket = fd
        port = Int(UInt16(bigEndian: actual.sin_port))
        queue.async { self.serve() }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }

    private func serve() {
        while true {
            var clientAddress = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(socket, $0, &length)
                }
            }
            guard client >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 8192)
            _ = recv(client, &buffer, buffer.count, 0)
            let headers = "\(statusLine)\r\nContent-Length: 1048576\r\nConnection: close\r\n\r\n"
            _ = headers.withCString { send(client, $0, strlen($0), 0) }
            // A body prefix is required: CFNetwork reports "connection lost"
            // for a 2xx whose connection closes before any body byte arrives,
            // instead of handing the headers to the delegate. The probe must
            // still finish at the headers — the remaining ~1 MB never arrives,
            // so a probe that waited for the body would time out and fail.
            let prefix = String(repeating: "x", count: 4096)
            _ = prefix.withCString { send(client, $0, strlen($0), 0) }
            _ = shutdown(client, SHUT_WR)
            while recv(client, &buffer, buffer.count, 0) > 0 {}
            Darwin.close(client)
        }
    }

    func stop() {
        Darwin.close(socket)
    }
}

final class HTTPProbeTests: XCTestCase {
    func testReportsFailureStatusWithoutWaitingForTheBody() async throws {
        let server = try HeaderOnlyServer(statusLine: "HTTP/1.1 503 Service Unavailable")
        defer { server.stop() }

        let status = await HTTPProbe.status(of: server.url, timeout: 5)

        XCTAssertEqual(status, 503)
    }

    func testReportsSuccessStatusFromTheSharedSession() async throws {
        let server = try HeaderOnlyServer(statusLine: "HTTP/1.1 200 OK")
        defer { server.stop() }

        // A second call must land on the already-created session and still get
        // its own status code.
        let first = await HTTPProbe.status(of: server.url, timeout: 5)
        let second = await HTTPProbe.status(of: server.url, timeout: 5)
        XCTAssertEqual(first, 200)
        XCTAssertEqual(second, 200)
    }

    func testConcurrentProbesKeepTheirOwnStatusCodes() async throws {
        let okServer = try HeaderOnlyServer(statusLine: "HTTP/1.1 200 OK")
        let failServer = try HeaderOnlyServer(statusLine: "HTTP/1.1 429 Too Many Requests")
        defer { okServer.stop(); failServer.stop() }

        async let first = HTTPProbe.status(of: okServer.url, timeout: 5)
        async let second = HTTPProbe.status(of: failServer.url, timeout: 5)
        let firstStatus = await first
        let secondStatus = await second

        XCTAssertEqual(firstStatus, 200)
        XCTAssertEqual(secondStatus, 429)
    }

    func testTransportFailureReportsNil() async {
        // Nothing listens on this freshly bound, closed port.
        let server = try? HeaderOnlyServer(statusLine: "HTTP/1.1 200 OK")
        let url = server?.url
        server?.stop()
        guard let url else { return }

        let status = await HTTPProbe.status(of: url, timeout: 3)
        XCTAssertNil(status)
    }
}
