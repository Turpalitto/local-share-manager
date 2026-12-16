import XCTest
@testable import LocalShareManager

final class LocalSharePathsTests: XCTestCase {
    func testCanonicalAppUUIDKeepsExistingIdentifier() {
        let id = "550e8400-e29b-41d4-a716-446655440000"
        XCTAssertEqual(LocalSharePaths.projectComponent(id), id)
    }

    func testPathSafeLegacyIDKeepsExistingIdentifier() {
        XCTAssertEqual(LocalSharePaths.projectComponent("legacy-id_1"), "legacy-id_1")
    }

    func testUnsafeIDIsEncodedIntoOneSafeComponent() {
        let id = "../../tmp/project"
        let component = LocalSharePaths.projectComponent(id)
        XCTAssertEqual(component, "x-2e2e2f2e2e2f746d702f70726f6a656374")
        XCTAssertFalse(component.contains("/"))
        XCTAssertFalse(component.contains(".."))
    }

    func testReservedEncodingPrefixDoesNotCollideWithAPathSafeID() {
        XCTAssertNotEqual(LocalSharePaths.projectComponent("/"), LocalSharePaths.projectComponent("x-2f"))
    }

    func testAllProjectStatePathsStayInsideTheirBaseDirectories() {
        let project = Project(
            id: "../../outside",
            name: "demo",
            path: "/tmp/demo",
            framework: "Vite",
            packageManager: "npm",
            command: "npm run dev",
            port: 5173
        )

        let pairs: [(URL, URL)] = [
            (LocalSharePaths.log(project, "server"), LocalSharePaths.logs),
            (LocalSharePaths.childPID(project), LocalSharePaths.states),
            (LocalSharePaths.urlFile(project), LocalSharePaths.states),
            (LocalSharePaths.tunnelState(project), LocalSharePaths.states),
            (LocalSharePaths.urlHistory(project), LocalSharePaths.states),
            (LocalSharePaths.plist(project, "server"), LocalSharePaths.agents)
        ]
        for (file, directory) in pairs {
            XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, directory.standardizedFileURL.path)
        }
    }

    func testRemovalFileListIncludesURLHistoryAndAllGeneratedArtifacts() {
        let project = Project(
            id: "safe-id",
            name: "demo",
            path: "/tmp/demo",
            framework: "Vite",
            packageManager: "npm",
            command: "npm run dev",
            port: 5173
        )
        let files = LocalSharePaths.projectFiles(project)
        XCTAssertTrue(files.contains(LocalSharePaths.urlHistory(project)))
        XCTAssertTrue(files.contains(LocalSharePaths.tunnelState(project)))
        XCTAssertTrue(files.contains(LocalSharePaths.plist(project, "server")))
        XCTAssertTrue(files.contains(LocalSharePaths.plist(project, "tunnel")))
        XCTAssertTrue(files.contains(LocalSharePaths.log(project, "tunnel").deletingPathExtension().appendingPathExtension("previous.log")))
        XCTAssertTrue(files.contains(LocalSharePaths.log(project, "build")))
        // Dependency installation logs into its own file so it cannot wipe the
        // previous server run's log.
        XCTAssertTrue(files.contains(LocalSharePaths.log(project, "install")))
        XCTAssertNotEqual(LocalSharePaths.log(project, "install"), LocalSharePaths.log(project, "server"))
        XCTAssertEqual(files.count, 12)
    }
}
