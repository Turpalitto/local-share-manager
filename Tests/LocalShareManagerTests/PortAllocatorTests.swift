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

    func testExactlyOneFreeSlotInWindow() {
        let busy = Set(3000...3098)
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 3000, inUse: busy, searchCount: 100), 3099)
    }
}
