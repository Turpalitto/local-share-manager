import XCTest
@testable import LocalShareManager

final class ProjectStorageTests: XCTestCase {
    private func makeProject(id: String = "abc", name: String = "demo", port: Int = 5173) -> Project {
        Project(id: id, name: name, path: "/tmp/\(name)", framework: "Vite", packageManager: "npm", command: "npm run dev", port: port)
    }

    func testRoundTrip() throws {
        let original = [makeProject()]
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode([Project].self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testDecodeSkipsCorruptEntryKeepsValidOnes() throws {
        let json = """
        [
          {"id":"ok1","name":"good","path":"/tmp/good","framework":"Vite","packageManager":"npm","command":"npm run dev","port":5173,"favorite":false,"autoStart":false,"recentAt":700000000},
          {"id":"bad","name":"broken"},
          {"id":"ok2","name":"fine","path":"/tmp/fine","framework":"Node.js","packageManager":"npm","command":"npm start","port":3000,"favorite":true,"autoStart":true,"recentAt":700000001}
        ]
        """
        let decoded = ProjectStorage.decodeProjects(from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded.map(\.id), ["ok1", "ok2"])
        XCTAssertEqual(decoded[1].favorite, true)
        XCTAssertEqual(decoded[1].autoStart, true)
    }

    func testDecodeNonArrayPayloadReturnsEmpty() {
        XCTAssertEqual(ProjectStorage.decodeProjects(from: Data("not json".utf8)), [])
        XCTAssertEqual(ProjectStorage.decodeProjects(from: Data("{}".utf8)), [])
        XCTAssertEqual(ProjectStorage.decodeProjects(from: Data()), [])
    }

    func testMissingOptionalFieldsFallBackToDefaults() throws {
        let json = """
        [{"id":"x","name":"n","path":"/p","framework":"Vite","packageManager":"npm","command":"c","port":1}]
        """
        let decoded = ProjectStorage.decodeProjects(from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].favorite, false)
        XCTAssertEqual(decoded[0].autoStart, false)
        XCTAssertFalse(decoded[0].id.isEmpty)
    }

    func testDecodedPortsAreKeptWithinValidTCPRange() {
        let json = """
        [
          {"id":"low","name":"low","path":"/low","framework":"Vite","packageManager":"npm","command":"c","port":0},
          {"id":"high","name":"high","path":"/high","framework":"Vite","packageManager":"npm","command":"c","port":70000}
        ]
        """
        let decoded = ProjectStorage.decodeProjects(from: Data(json.utf8))
        XCTAssertEqual(decoded.map(\.port), [1, 65535])
    }

    func testMissingRequiredFieldDropsEntry() throws {
        let json = """
        [{"id":"x","name":"n","path":"/p","framework":"Vite","packageManager":"npm","command":"c"}]
        """
        XCTAssertEqual(ProjectStorage.decodeProjects(from: Data(json.utf8)), [])
    }
}
