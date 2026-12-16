import XCTest
@testable import LocalShareManager

final class ProjectDetectorTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lsm-detect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func write(_ name: String, _ contents: String) throws {
        try contents.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func testViteProjectDetected() throws {
        try write("package.json", #"{"scripts":{"dev":"vite"},"dependencies":{"vite":"^7.0.0"}}"#)
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Vite")
        XCTAssertEqual(d.port, 5173)
        XCTAssertEqual(d.packageManager, "npm")
        XCTAssertTrue(d.command.contains("npm run dev"), d.command)
        XCTAssertTrue(d.command.contains("--host 0.0.0.0"), d.command)
    }

    func testPnpmLockfileWinsOverNpm() throws {
        try write("package.json", #"{"scripts":{"dev":"vite"}}"#)
        try write("pnpm-lock.yaml", "lockfileVersion: '9.0'")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.packageManager, "pnpm")
        XCTAssertTrue(d.command.hasPrefix("pnpm run dev"), d.command)
    }

    func testYarnLockfileWinsOverNpm() throws {
        try write("package.json", #"{"scripts":{"dev":"vite"}}"#)
        try write("yarn.lock", "# yarn lockfile v1")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.packageManager, "yarn")
        XCTAssertTrue(d.command.hasPrefix("yarn dev"), d.command)
    }

    func testBunLockfileDetected() throws {
        try write("package.json", #"{"scripts":{"dev":"vite"}}"#)
        try write("bun.lock", "{}")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.packageManager, "bun")
    }

    func testNextJSProjectDetected() throws {
        try write("package.json", #"{"scripts":{"dev":"next dev"},"dependencies":{"next":"^15.0.0"}}"#)
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Next.js")
        XCTAssertEqual(d.port, 3000)
        XCTAssertTrue(d.command.contains("--hostname 0.0.0.0"), d.command)
    }

    func testScriptPreferenceDevThenStartThenServe() throws {
        try write("package.json", #"{"scripts":{"serve":"vite preview","start":"node server.js"}}"#)
        let d = ProjectDetector.detect(at: dir)
        XCTAssertTrue(d.command.contains("start"), d.command)
    }

    func testFlutterWebDetected() throws {
        try write("pubspec.yaml", "name: my_app\n")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Flutter Web")
        XCTAssertEqual(d.port, 5000)
        XCTAssertTrue(d.command.contains("--web-port 5000"), d.command)
    }

    func testDjangoDetected() throws {
        try write("manage.py", "print('hi')\n")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Django")
        XCTAssertEqual(d.port, 8000)
        XCTAssertTrue(d.command.contains("runserver 0.0.0.0:8000"), d.command)
    }

    func testFastAPIDetectedFromRequirements() throws {
        try write("requirements.txt", "fastapi==0.115.0\nuvicorn==0.30.0\n")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "FastAPI")
        XCTAssertEqual(d.port, 8000)
        XCTAssertTrue(d.command.contains("--port 8000"), d.command)
    }

    func testFlaskDetectedFromPyproject() throws {
        try write("pyproject.toml", "[tool.poetry]\nname = 'x'\n[project]\ndependencies = ['flask>=3']\n")
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Flask")
        XCTAssertEqual(d.port, 5000)
    }

    func testEmptyDirectoryFallsBackToHTTPServer() throws {
        let d = ProjectDetector.detect(at: dir)
        XCTAssertEqual(d.framework, "Local website")
        XCTAssertTrue(d.command.contains("http.server 8000"), d.command)
        XCTAssertEqual(d.port, 8000)
    }

    func testNameDerivedFromFolder() throws {
        let named = dir.appendingPathComponent("my-cool_app", isDirectory: true)
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: true)
        let d = ProjectDetector.detect(at: named)
        XCTAssertEqual(d.name, "my cool app")
    }
}
