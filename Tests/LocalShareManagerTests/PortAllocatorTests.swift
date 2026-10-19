import XCTest
@testable import LocalShareManager

final class PortAllocatorTests: XCTestCase {
    func testPrefersFreePreferredPort() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 5173, inUse: []), 5173)
    }

    func testSkipsInUsePorts() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 5173, inUse: [5173, 5174]), 5175)
    }

    func testIgnoresPortsOutsideSearchWindow() {
        // 5000 busy (AirPlay receiver) but out of the ±100 window from 5173.
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 5173, inUse: [5000]), 5173)
    }

    func testPortRangeValidationAndClamping() {
        XCTAssertTrue(ProjectPortAllocator.isValid(1))
        XCTAssertTrue(ProjectPortAllocator.isValid(65535))
        XCTAssertFalse(ProjectPortAllocator.isValid(0))
        XCTAssertFalse(ProjectPortAllocator.isValid(65536))
        XCTAssertEqual(ProjectPortAllocator.clamped(Int.min), 1)
        XCTAssertEqual(ProjectPortAllocator.clamped(Int.max), 65535)
    }

    func testClampsPreferredBelowOne() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: -50, inUse: []), 1)
    }

    func testClampsAt65535() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 65535, inUse: []), 65535)
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 65535, inUse: [65535]), nil)
    }

    func testReturnsNilWhenWindowExhausted() {
        let busy = Set(4000...4099)
        XCTAssertNil(ProjectPortAllocator.firstAvailable(preferred: 4000, inUse: busy, searchCount: 100))
    }

    func testZeroSearchCountReturnsNil() {
        XCTAssertNil(ProjectPortAllocator.firstAvailable(preferred: 5173, inUse: [], searchCount: 0))
    }

    func testVeryLargeSearchCountDoesNotOverflow() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 65534, inUse: [65534], searchCount: Int.max), 65535)
        XCTAssertNil(ProjectPortAllocator.firstAvailable(preferred: 65534, inUse: [65534, 65535], searchCount: Int.max))
    }

    func testExactlyOneFreeSlotInWindow() {
        let busy = Set(3000...3098)
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 3000, inUse: busy, searchCount: 100), 3099)
    }

    func testClosestListeningPortStaysInsideRequestedWindow() {
        XCTAssertEqual(
            ProjectPortAllocator.closestListeningPort([9229, 5174, 5173], preferred: 5173, in: 5153...5193),
            5173
        )
        XCTAssertNil(ProjectPortAllocator.closestListeningPort([9229, 8000], preferred: 5173, in: 5153...5193))
    }

    func testClosestListeningPortBreaksTiesTowardLowerPort() {
        XCTAssertEqual(ProjectPortAllocator.closestListeningPort([5174, 5172], preferred: 5173, in: 5153...5193), 5172)
    }
}
