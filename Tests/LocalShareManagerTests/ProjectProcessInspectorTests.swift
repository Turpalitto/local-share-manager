import XCTest
import Darwin
@testable import LocalShareManager

final class ProjectProcessInspectorTests: XCTestCase {
    func testEmptyRefreshSnapshotDoesNotSpawnProcessProbes() async {
        let observations = await ProjectProcessInspector.observeAll([])
        XCTAssertTrue(observations.isEmpty)
    }

    /// Real `lsof -Fpn` output, as printed by this machine: one `p` line per
    /// process, then `f`/`n` pairs per socket (the same socket repeats for
    /// IPv4 and IPv6).
    func testParsesLsofFieldOutputIntoListenersByPid() {
        let output = """
        p511
        f12
        n*:55306
        f13
        n*:55306
        f19
        n*:52857
        p521
        f9
        n*:7000
        f11
        n*:5000
        p1324
        f423
        n127.0.0.1:50957
        """

        let listeners = SystemSnapshotParser.listeners(fromFieldOutput: output)

        XCTAssertEqual(listeners[511], [ListenerEndpoint(host: "*", port: 55306), ListenerEndpoint(host: "*", port: 52857)])
        XCTAssertEqual(listeners[521], [ListenerEndpoint(host: "*", port: 7000), ListenerEndpoint(host: "*", port: 5000)])
        XCTAssertEqual(listeners[1324], [ListenerEndpoint(host: "127.0.0.1", port: 50957)])
        XCTAssertNil(listeners[999999])
    }

    func testEndpointAcceptsWildcardIPv4AndBracketedIPv6Only() {
        XCTAssertEqual(SystemSnapshotParser.endpoint(fromName: "*:5173"), ListenerEndpoint(host: "*", port: 5173))
        XCTAssertEqual(SystemSnapshotParser.endpoint(fromName: "0.0.0.0:8000"), ListenerEndpoint(host: "0.0.0.0", port: 8000))
        XCTAssertEqual(SystemSnapshotParser.endpoint(fromName: "[::1]:8080"), ListenerEndpoint(host: "::1", port: 8080))
        XCTAssertEqual(SystemSnapshotParser.endpoint(fromName: ":::5000"), ListenerEndpoint(host: "::", port: 5000))
        XCTAssertNil(SystemSnapshotParser.endpoint(fromName: "*:0"))
        XCTAssertNil(SystemSnapshotParser.endpoint(fromName: "*:70000"))
        XCTAssertNil(SystemSnapshotParser.endpoint(fromName: "nopath"))
        XCTAssertNil(SystemSnapshotParser.endpoint(fromName: "localhost:http"))
    }

    func testReachabilityMatchesTheOldLsofPerPortCheck() {
        let wifi = "192.168.1.50"
        XCTAssertTrue(ListenerEndpoint(host: "*", port: 5173).reachableFrom(wifiAddress: wifi))
        XCTAssertTrue(ListenerEndpoint(host: "0.0.0.0", port: 5173).reachableFrom(wifiAddress: wifi))
        XCTAssertTrue(ListenerEndpoint(host: "::", port: 5173).reachableFrom(wifiAddress: wifi))
        XCTAssertTrue(ListenerEndpoint(host: "192.168.1.50", port: 5173).reachableFrom(wifiAddress: wifi))
        XCTAssertFalse(ListenerEndpoint(host: "127.0.0.1", port: 5173).reachableFrom(wifiAddress: wifi))
        XCTAssertFalse(ListenerEndpoint(host: "192.168.1.99", port: 5173).reachableFrom(wifiAddress: wifi))
        // No interface address: only wildcard listeners are reachable then.
        XCTAssertTrue(ListenerEndpoint(host: "*", port: 5173).reachableFrom(wifiAddress: nil))
        XCTAssertFalse(ListenerEndpoint(host: "192.168.1.50", port: 5173).reachableFrom(wifiAddress: nil))
    }

    /// End-to-end: the shared snapshot must actually see a socket this test
    /// process opens, otherwise every probe would silently report "stopped".
    func testSharedSnapshotSeesARealListenerOfThisProcess() throws {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sock, 0)
        defer { close(sock) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(sock, 5), 0)

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &length)
            }
        }
        XCTAssertEqual(named, 0)
        let port = Int(UInt16(bigEndian: actual.sin_port))

        let snapshot = ProjectProcessInspector.sharedSnapshot()
        let selfPID = Int(getpid())
        let mine = snapshot.listeners[selfPID] ?? []
        XCTAssertTrue(mine.contains { $0.host == "127.0.0.1" && $0.port == port },
                      "expected pid \(selfPID) on 127.0.0.1:\(port), saw \(mine)")
        // `ps` can be blocked in a sandboxed test runner; the process table is
        // empty there and the ancestry assertion cannot be evaluated.
        if !snapshot.parents.isEmpty {
            XCTAssertTrue(ProcessTree.descendants(of: Int(getppid()), in: snapshot.parents).contains(selfPID))
        }
        if snapshot.wifiAddress == nil {
            throw XCTSkip("No private Wi-Fi/Ethernet address in this environment")
        }
        XCTAssertNotNil(snapshot.wifiAddress)
    }

    func testManagedServerPortTakesPrecedenceWithoutExternalScan() {
        let resolution = ProjectProcessInspector.resolvePort(
            managedPort: 5174,
            cachedExternalPort: 8080,
            externalCacheIsFresh: false
        ) {
            XCTFail("Should not scan when the managed server port is known")
            return nil
        }

        XCTAssertEqual(resolution, ProjectPortResolution(port: 5174, didScanExternalPort: false, externalPort: nil))
    }

    func testFreshNegativeExternalCacheAvoidsRepeatingScan() {
        let resolution = ProjectProcessInspector.resolvePort(
            managedPort: nil,
            cachedExternalPort: nil,
            externalCacheIsFresh: true
        ) {
            XCTFail("A fresh negative cache entry should be reused")
            return 5173
        }

        XCTAssertEqual(resolution, ProjectPortResolution(port: nil, didScanExternalPort: false, externalPort: nil))
    }

    func testStaleExternalCacheTriggersAndRecordsNewScan() {
        var scanCount = 0
        let resolution = ProjectProcessInspector.resolvePort(
            managedPort: nil,
            cachedExternalPort: 5173,
            externalCacheIsFresh: false
        ) {
            scanCount += 1
            return 5174
        }

        XCTAssertEqual(scanCount, 1)
        XCTAssertEqual(resolution, ProjectPortResolution(port: 5174, didScanExternalPort: true, externalPort: 5174))
    }

    func testUnsuccessfulExternalScanCanBeCachedAsNegative() {
        let resolution = ProjectProcessInspector.resolvePort(
            managedPort: nil,
            cachedExternalPort: 5173,
            externalCacheIsFresh: false
        ) { nil }

        XCTAssertEqual(resolution, ProjectPortResolution(port: nil, didScanExternalPort: true, externalPort: nil))
    }
}
