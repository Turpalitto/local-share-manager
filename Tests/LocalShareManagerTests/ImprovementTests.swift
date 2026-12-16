import XCTest
@testable import LocalShareManager

final class CloudflaredLocatorTests: XCTestCase {
    func testCandidatesPreferOverrideThenBundleThenStandardLocations() {
        let candidates = CloudflaredLocator.candidates(
            home: "/Users/demo",
            environment: ["LOCALSHARE_CLOUDFLARED": "/custom/cloudflared", "PATH": "/opt/tools/bin:/usr/bin:/opt/tools/bin"],
            bundled: ["/Applications/Local Share Manager.app/Contents/Helpers/cloudflared"]
        )
        XCTAssertEqual(candidates.first, "/custom/cloudflared")
        XCTAssertEqual(candidates[1], "/Applications/Local Share Manager.app/Contents/Helpers/cloudflared")
        XCTAssertTrue(candidates.contains("/Users/demo/.local/bin/cloudflared"))
        XCTAssertTrue(candidates.contains("/opt/homebrew/bin/cloudflared"))
        XCTAssertTrue(candidates.contains("/usr/local/bin/cloudflared"))
        XCTAssertTrue(candidates.contains("/opt/tools/bin/cloudflared"))
        // PATH duplicates and the repeated /usr/bin entry are collapsed.
        XCTAssertEqual(candidates.filter { $0 == "/opt/tools/bin/cloudflared" }.count, 1)
        XCTAssertEqual(candidates.filter { $0 == "/usr/bin/cloudflared" }.count, 1)
    }

    func testLocatePicksTheFirstExistingExecutable() {
        let found = CloudflaredLocator.locate(
            home: "/Users/demo",
            environment: ["PATH": "/opt/tools/bin"],
            bundled: ["/app/cloudflared"],
            isExecutable: { $0 == "/opt/homebrew/bin/cloudflared" || $0 == "/opt/tools/bin/cloudflared" }
        )
        XCTAssertEqual(found, "/opt/homebrew/bin/cloudflared")
    }

    func testLocateReturnsNilWhenNotInstalled() {
        let found = CloudflaredLocator.locate(
            home: "/Users/demo",
            environment: ["PATH": "/usr/bin:/bin"],
            bundled: [],
            isExecutable: { _ in false }
        )
        XCTAssertNil(found)
    }
}

final class TunnelPlannerTests: XCTestCase {
    private func project(mode: String = TunnelMode.quick, host: String = "") -> Project {
        Project(id: "p1", name: "demo", path: "/tmp/demo", framework: "Vite", packageManager: "npm",
                command: "npm run dev", port: 5173, tunnelMode: mode, publicHostname: host)
    }

    func testQuickTunnelPlanKeepsTheTransportAndHostHeaderFlags() {
        let plan = TunnelPlanner.plan(project: project(), port: 5173, cloudflared: "/usr/local/bin/cloudflared", token: nil)
        XCTAssertEqual(plan.program.first, "/usr/local/bin/cloudflared")
        XCTAssertTrue(plan.program.contains("http://localhost:5173"))
        XCTAssertTrue(plan.program.contains("--http-host-header"))
        XCTAssertTrue(plan.program.contains("--protocol"))
        XCTAssertTrue(plan.program.contains("--no-autoupdate"))
        XCTAssertNil(plan.stablePublicURL)
        XCTAssertTrue(plan.requiresProvisionedURL)
    }

    func testCustomTunnelPlanRunsWithTokenAndStableHostname() {
        let plan = TunnelPlanner.plan(
            project: project(mode: TunnelMode.custom, host: "https://App.Example.com/"),
            port: 5173,
            cloudflared: "/opt/homebrew/bin/cloudflared",
            token: "  secret-token  "
        )
        XCTAssertEqual(plan.program, [
            "/opt/homebrew/bin/cloudflared", "tunnel", "--no-autoupdate", "--protocol", "http2",
            "run", "--token", "secret-token"
        ])
        XCTAssertEqual(plan.stablePublicURL, "https://app.example.com")
        XCTAssertFalse(plan.requiresProvisionedURL)
    }

    func testHostnameNormalizationRejectsUnusableValues() {
        XCTAssertEqual(TunnelPlanner.normalizeHostname("  App.Example.com "), "app.example.com")
        XCTAssertEqual(TunnelPlanner.normalizeHostname("https://app.example.com/"), "app.example.com")
        XCTAssertEqual(TunnelPlanner.normalizeHostname("a.b-c.example.co.uk"), "a.b-c.example.co.uk")
        XCTAssertNil(TunnelPlanner.normalizeHostname(""))
        XCTAssertNil(TunnelPlanner.normalizeHostname("localhost"))
        XCTAssertNil(TunnelPlanner.normalizeHostname("https://"))
        XCTAssertNil(TunnelPlanner.normalizeHostname("bad host.example.com"))
        XCTAssertNil(TunnelPlanner.normalizeHostname("-bad.example.com"))
        XCTAssertNil(TunnelPlanner.normalizeHostname("a..example.com"))
    }

    func testCustomTunnelValidation() {
        XCTAssertNil(TunnelPlanner.validationError(project: project(), token: nil))
        XCTAssertNotNil(TunnelPlanner.validationError(project: project(mode: TunnelMode.custom, host: "app.example.com"), token: ""))
        XCTAssertNotNil(TunnelPlanner.validationError(project: project(mode: TunnelMode.custom, host: "not a host"), token: "t"))
        XCTAssertNil(TunnelPlanner.validationError(project: project(mode: TunnelMode.custom, host: "app.example.com"), token: "t"))
    }

    func testProjectDecodesTunnelDefaultsAndRoundTripsCustomMode() throws {
        let legacy = """
        {"id":"p","name":"demo","path":"/tmp/demo","framework":"Vite","packageManager":"npm","command":"npm run dev","port":5173}
        """
        let decoded = try JSONDecoder().decode(Project.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.tunnelMode, TunnelMode.quick)
        XCTAssertEqual(decoded.publicHostname, "")
        XCTAssertNil(decoded.customPublicURL)

        let custom = project(mode: TunnelMode.custom, host: "app.example.com")
        let roundTripped = try JSONDecoder().decode(Project.self, from: try JSONEncoder().encode(custom))
        XCTAssertEqual(roundTripped.tunnelMode, TunnelMode.custom)
        XCTAssertEqual(roundTripped.publicHostname, "app.example.com")
        XCTAssertEqual(roundTripped.customPublicURL, "https://app.example.com")
    }

    @MainActor
    func testStoreStoresTokensInTheInjectedStoreAndClearsThemOnRemoval() async {
        let tokens = InMemoryTunnelTokenStore()
        let store = ProjectStore(loadFromDisk: false, tokenStore: tokens, publicStatus: { _ in 200 })
        var p = project(mode: TunnelMode.custom, host: "app.example.com")
        p.path = "/tmp/lsm-token-test-\(UUID().uuidString)"
        store.projects = [p]
        store.setTunnelToken("abc123", for: p.id)
        XCTAssertEqual(store.tunnelToken(for: p), "abc123")
        XCTAssertEqual(tokens.token(for: p.id), "abc123")

        store.setTunnelToken("   ", for: p.id)
        XCTAssertEqual(store.tunnelToken(for: p), "")
        XCTAssertNil(tokens.token(for: p.id))

        store.setTunnelToken("again", for: p.id)
        await store.remove(p)
        XCTAssertNil(tokens.token(for: p.id))
    }

    @MainActor
    func testSharingACustomTunnelWithoutTokenReportsAnErrorInsteadOfStarting() {
        let store = ProjectStore(loadFromDisk: false, tokenStore: InMemoryTunnelTokenStore(), publicStatus: { _ in 200 })
        var p = project(mode: TunnelMode.custom, host: "app.example.com")
        p.path = "/tmp/lsm-validation-\(UUID().uuidString)"
        store.projects = [p]
        store.shareWarningAccepted = true
        store.requestShare(p)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.busy.isEmpty)
    }
}

final class ProductionPlanTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-plan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ relative: String, _ contents: String, modified: Date? = nil) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }

    func testSupportedFrameworksCoverBuildAndPreviewPairs() {
        for framework in ["Vite", "SvelteKit", "Astro", "Nuxt"] {
            XCTAssertTrue(ProductionMode.supports(framework: framework), framework)
        }
        XCTAssertFalse(ProductionMode.supports(framework: "Next.js"))
        XCTAssertFalse(ProductionMode.supports(framework: "Django"))
    }

    func testAstroPlanBuildsAndPreviews() {
        let plan = ProductionMode.plan(framework: "Astro", packageManager: "npm", port: 4321, projectRoot: root)
        XCTAssertEqual(plan?.buildCommand, "npm exec -- astro build")
        XCTAssertEqual(plan?.serveCommand, "npm exec -- astro preview --host 0.0.0.0 --port 4321")
        XCTAssertEqual(plan?.outputMarker, "dist/index.html")
    }

    func testNuxtPlanUsesPortAndHostEnvironment() {
        let plan = ProductionMode.plan(framework: "Nuxt", packageManager: "pnpm", port: 3000, projectRoot: root)
        XCTAssertEqual(plan?.buildCommand, "pnpm exec nuxt build")
        XCTAssertEqual(plan?.serveCommand, "PORT=3000 HOST=0.0.0.0 pnpm exec nuxt preview")
        XCTAssertEqual(plan?.outputMarker, ".output/server/index.mjs")
    }

    func testSvelteKitUsesVitePreview() {
        let plan = ProductionMode.plan(framework: "SvelteKit", packageManager: "yarn", port: 5173, projectRoot: root)
        XCTAssertEqual(plan?.serveCommand, "yarn vite preview --host 0.0.0.0 --port 5173 --strictPort")
    }

    func testBuildPrefersTheProjectsOwnBuildScript() throws {
        try write("package.json", #"{"scripts":{"build":"vue-tsc -b && vite build"}}"#)
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Vite", packageManager: "npm", projectRoot: root), "npm run build")
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Vite", packageManager: "pnpm", projectRoot: root), "pnpm run build")
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Vite", packageManager: "yarn", projectRoot: root), "yarn build")
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Vite", packageManager: "bun", projectRoot: root), "bun run build")
    }

    func testMissingBuildScriptFallsBackToTheToolchainCommand() throws {
        try write("package.json", #"{"scripts":{"dev":"vite"}}"#)
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Vite", packageManager: "npm", projectRoot: root), "npm exec -- vite build")
        XCTAssertEqual(ProductionMode.resolvedBuildCommand(framework: "Astro", packageManager: "npm", projectRoot: root), "npm exec -- astro build")
    }

    func testFreshnessCoversEnvAndLockfiles() throws {
        let plan = ProductionMode.plan(framework: "Vite", packageManager: "npm", port: 5173, projectRoot: root)!
        let base = Date()
        try write("src/app.ts", "x", modified: base)
        try write("dist/index.html", "x", modified: base.addingTimeInterval(60))
        XCTAssertFalse(ProductionMode.needsBuild(projectRoot: root, plan: plan))

        try write(".env.production", "VITE_API=1", modified: base.addingTimeInterval(120))
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root, plan: plan))

        try write(".env.production", "VITE_API=1", modified: base)
        try write("package-lock.json", "{}", modified: base.addingTimeInterval(120))
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root, plan: plan))
    }

    func testFreshnessUsesTheFrameworkOutputMarker() throws {
        let plan = ProductionMode.plan(framework: "Nuxt", packageManager: "npm", port: 3000, projectRoot: root)!
        let base = Date()
        try write("app.vue", "x", modified: base)
        try write(".output/server/index.mjs", "x", modified: base.addingTimeInterval(60))
        XCTAssertFalse(ProductionMode.needsBuild(projectRoot: root, plan: plan))
        // A Vite `dist` is not Nuxt's output.
        try write("dist/index.html", "x", modified: base.addingTimeInterval(60))
        try FileManager.default.removeItem(at: root.appendingPathComponent(".output/server/index.mjs"))
        XCTAssertTrue(ProductionMode.needsBuild(projectRoot: root, plan: plan))
    }

    func testLaunchCommandUsesFrameworkServeCommand() {
        var p = Project(id: "p", name: "astro", path: "/tmp/astro", framework: "Astro",
                        packageManager: "npm", command: "npm run dev", port: 4321, production: true)
        XCTAssertEqual(p.launchCommand, "npm exec -- astro preview --host 0.0.0.0 --port 4321")
        p.framework = "Nuxt"; p.port = 3000
        XCTAssertEqual(p.launchCommand, "PORT=3000 HOST=0.0.0.0 npm exec -- nuxt preview")
    }
}

final class DirectJobTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lsm-direct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testRegistryStopsARunningProcess() throws {
        let registry = DirectJobRegistry()
        let label = "com.localshare.test.\(UUID().uuidString)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        registry.register(process, label: label)
        XCTAssertEqual(registry.pid(for: label), Int(process.processIdentifier))
        XCTAssertTrue(registry.hasRunningJobs())

        registry.stop(label)
        process.waitUntilExit()
        XCTAssertNil(registry.pid(for: label))
        XCTAssertFalse(registry.hasRunningJobs())
    }

    func testTunnelLauncherStartsThePlanAndWritesItsLog() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let label = "com.localshare.test.tunnel.\(UUID().uuidString)"
        let log = dir.appendingPathComponent("tunnel.log")
        let plan = TunnelLaunchPlan(program: ["/bin/sh", "-c", "echo started; sleep 30"], stablePublicURL: nil, requiresProvisionedURL: true)

        let pid = try await Task.detached {
            try DirectJobLauncher.launchTunnel(plan: plan, label: label, logURL: log, home: dir.path)
        }.value
        defer { DirectJobRegistry.shared.stop(label) }
        XCTAssertGreaterThan(pid, 0)
        XCTAssertEqual(DirectJobRegistry.shared.pid(for: label), pid)
        for _ in 0..<40 where !(readTail(of: log).contains("started")) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(readTail(of: log).contains("started"))
    }
}

final class PythonPortCommandTests: XCTestCase {
    func testGenericPythonHTTPServerPortIsRewritten() {
        let result = ProjectPortCommand.applying(
            port: 8123,
            to: "python3 -m http.server 8000 --bind 0.0.0.0",
            framework: "Python",
            packageManager: "Python"
        )
        XCTAssertTrue(result.contains("http.server 8123"), result)
        XCTAssertFalse(result.contains("http.server 8000"), result)
        XCTAssertTrue(result.contains("PORT=8123"), result)
    }
}
