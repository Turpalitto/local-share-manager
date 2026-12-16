import XCTest
@testable import LocalShareManager

final class ProductionModeTests: XCTestCase {
    func testOnlyViteIsServedAsAStaticBundle() {
        XCTAssertTrue(ProductionMode.supports(framework: "Vite"))
        // Other frameworks need their own build/serve pair; silently serving a
        // stale dist would be worse than keeping the dev command.
        XCTAssertFalse(ProductionMode.supports(framework: "Next.js"))
        XCTAssertFalse(ProductionMode.supports(framework: "Django"))
    }

    func testBuildUsesTheProjectsOwnToolchain() {
        XCTAssertEqual(ProductionMode.buildCommand(packageManager: "npm"), "npm exec -- vite build")
        XCTAssertEqual(ProductionMode.buildCommand(packageManager: "pnpm"), "pnpm exec vite build")
        XCTAssertEqual(ProductionMode.buildCommand(packageManager: "yarn"), "yarn vite build")
        XCTAssertEqual(ProductionMode.buildCommand(packageManager: "bun"), "bunx vite build")
    }

    func testServeBindsAllInterfacesAndPinsThePort() {
        let command = ProductionMode.serveCommand(packageManager: "npm", port: 5173)
        XCTAssertEqual(command, "npm exec -- vite preview --host 0.0.0.0 --port 5173 --strictPort")
        XCTAssertTrue(command.contains("--host 0.0.0.0"), command)
    }

    func testLaunchCommandSwitchesOnlyInProductionMode() {
        var project = Project(
            id: "p", name: "demo", path: "/tmp/demo", framework: "Vite",
            packageManager: "npm", command: "npm run dev -- --host 0.0.0.0", port: 5173
        )
        XCTAssertEqual(project.launchCommand, "npm run dev -- --host 0.0.0.0")

        project.production = true
        XCTAssertEqual(project.launchCommand, ProductionMode.serveCommand(packageManager: "npm", port: 5173))
    }

    func testNonViteProjectKeepsItsCommandEvenWhenFlagged() {
        let project = Project(
            id: "p", name: "api", path: "/tmp/api", framework: "Django",
            packageManager: "Python", command: "python manage.py runserver 8000", port: 8000, production: true
        )
        XCTAssertEqual(project.launchCommand, "python manage.py runserver 8000")
    }

    func testProductionFlagSurvivesEncodingAndDefaultsToOff() throws {
        var project = Project(
            id: "p", name: "demo", path: "/tmp/demo", framework: "Vite",
            packageManager: "npm", command: "npm run dev", port: 5173, production: true
        )
        let encoded = try JSONEncoder().encode(project)
        XCTAssertTrue(try JSONDecoder().decode(Project.self, from: encoded).production)

        // Records written before the flag existed must still decode.
        project.production = false
        let legacy = """
        {"id":"p","name":"demo","path":"/tmp/demo","framework":"Vite","packageManager":"npm","command":"npm run dev","port":5173}
        """
        let decoded = try JSONDecoder().decode(Project.self, from: Data(legacy.utf8))
        XCTAssertFalse(decoded.production)
    }

    func testFailureExcerptSkipsNoiseAndKeepsTheError() {
        let log = """
        $ npm exec -- vite build

        > demo@0.2.0 build
        > vite build

        vite v7.0.4 building for production...
        src/game/scene.ts:12:5 - error TS2304: Cannot find name 'foo'.
        """
        let excerpt = ProductionBuilder.failureExcerpt(from: log)
        XCTAssertTrue(excerpt.contains("Cannot find name 'foo'"), excerpt)
        XCTAssertFalse(excerpt.contains("$ npm exec"), excerpt)
    }

    func testFailureExcerptOfAnEmptyLogIsEmpty() {
        XCTAssertEqual(ProductionBuilder.failureExcerpt(from: ""), "")
        XCTAssertEqual(ProductionBuilder.failureExcerpt(from: "\n\n  \n"), "")
    }
}

final class ProductionFreshnessTests: XCTestCase {
    private var root: URL!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        root = fileManager.temporaryDirectory.appendingPathComponent("lsm-fresh-\(UUID().uuidString)")
        try fileManager.createDirectory(at: root.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fileManager.removeItem(at: root)
    }

    private func write(_ relative: String, modified: Date) throws {
        let url = root.appendingPathComponent(relative)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    func testMissingBundleNeedsABuild() {
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root))
    }

    func testFreshBundleDoesNotNeedABuild() throws {
        let base = Date()
        try write("src/app.ts", modified: base)
        // The build always finishes after it reads the sources.
        try write("dist/index.html", modified: base.addingTimeInterval(60))
        XCTAssertFalse(ProductionMode.needsBuild(projectRoot: root))
    }

    func testEditedSourceMakesTheBundleStale() throws {
        let now = Date()
        try write("dist/index.html", modified: now.addingTimeInterval(-600))
        try write("src/app.ts", modified: now)
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root))
    }

    func testNestedSourceCounts() throws {
        let now = Date()
        try write("dist/index.html", modified: now.addingTimeInterval(-600))
        try write("src/game/scenes/yard.ts", modified: now)
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root))
    }

    func testNewArtworkMakesTheBundleStale() throws {
        // Vite copies public/ verbatim, so new art never reaches a stale dist.
        let now = Date()
        try write("dist/index.html", modified: now.addingTimeInterval(-600))
        try write("public/art/yard-era-8.webp", modified: now)
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root))
    }

    func testIgnoredFoldersDoNotTriggerARebuild() throws {
        let base = Date()
        try write("dist/index.html", modified: base.addingTimeInterval(60))
        try write("node_modules/pkg/index.js", modified: base.addingTimeInterval(120))
        try write("dist/assets/old.js", modified: base.addingTimeInterval(120))
        XCTAssertFalse(ProductionMode.needsBuild(projectRoot: root))
    }
}
