import XCTest
@testable import LocalShareManager

final class PackageManagerCommandTests: XCTestCase {
    func testKnownPackageManagersProduceFixedInstallArguments() {
        XCTAssertEqual(PackageManagerCommand.installArguments(for: "npm"), ["npm", "install"])
        XCTAssertEqual(PackageManagerCommand.installArguments(for: "pnpm"), ["pnpm", "install"])
        XCTAssertEqual(PackageManagerCommand.installArguments(for: "yarn"), ["yarn", "install"])
        XCTAssertEqual(PackageManagerCommand.installArguments(for: "bun"), ["bun", "install"])
    }

    func testUnknownOrShellInjectedPackageManagerIsRejected() {
        XCTAssertNil(PackageManagerCommand.installArguments(for: "Python"))
        XCTAssertNil(PackageManagerCommand.installArguments(for: "npm; touch /tmp/owned"))
        XCTAssertNil(PackageManagerCommand.installArguments(for: "$(id)"))
    }
}
