import XCTest
@testable import LocalShareManager

final class SmokeTests: XCTestCase {
    func testAllocatorPrefersFreePort() {
        XCTAssertEqual(ProjectPortAllocator.firstAvailable(preferred: 5173, inUse: []), 5173)
    }
}
