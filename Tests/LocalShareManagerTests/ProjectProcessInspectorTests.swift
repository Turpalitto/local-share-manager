import XCTest
@testable import LocalShareManager

final class ProjectProcessInspectorTests: XCTestCase {
    func testEmptyRefreshSnapshotDoesNotSpawnProcessProbes() async {
        let observations = await ProjectProcessInspector.observeAll([])
        XCTAssertTrue(observations.isEmpty)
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
