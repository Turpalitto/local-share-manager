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
            (LocalSharePaths.serverConfig(project), LocalSharePaths.states),
            (LocalSharePaths.urlFile(project), LocalSharePaths.states),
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
        XCTAssertTrue(files.contains(LocalSharePaths.plist(project, "server")))
        XCTAssertTrue(files.contains(LocalSharePaths.plist(project, "tunnel")))
        XCTAssertEqual(files.count, 8)
    }
}
