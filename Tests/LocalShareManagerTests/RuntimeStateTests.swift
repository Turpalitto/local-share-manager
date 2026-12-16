import XCTest
@testable import LocalShareManager

final class ProjectRuntimeTests: XCTestCase {
    func testStatusHelpers() {
        XCTAssertTrue(ProjectStatus.error("x").isError)
        XCTAssertFalse(ProjectStatus.stopped.isError)
        XCTAssertTrue(ProjectStatus.online(5173, "https://a.trycloudflare.com").isOnline)
        XCTAssertTrue(ProjectStatus.tunnelStarting(5173).isTunnelStarting)
        XCTAssertEqual(ProjectStatus.online(5173, "u").localPort, 5173)
        XCTAssertEqual(ProjectStatus.localOnly(8080).localPort, 8080)
        XCTAssertNil(ProjectStatus.starting.localPort)
    }

    func testNeedsAttentionCoversErrorsAndDeadTunnels() {
        XCTAssertFalse(ProjectRuntime().needsAttention)
        XCTAssertTrue(ProjectRuntime(status: .error("boom")).needsAttention)
        // A dead tunnel is localOnly with an explanatory message.
        XCTAssertTrue(ProjectRuntime(status: .localOnly(5173), message: "Tunnel not found").needsAttention)
        XCTAssertFalse(ProjectRuntime(status: .online(5173, "u"), verified: true, healthChecked: true).needsAttention)
    }

    func testMenuBarSymbolPrefersAttentionOverOnline() {
        XCTAssertEqual(MenuBarStatus.symbol(needsAttention: true, hasOnline: true), "exclamationmark.triangle.fill")
        XCTAssertEqual(MenuBarStatus.symbol(needsAttention: false, hasOnline: true), "network")
        XCTAssertEqual(MenuBarStatus.symbol(needsAttention: false, hasOnline: false), "network.slash")
    }

    func testFailedPublicHTTPCheckNeedsAttentionWithoutDiscardingTheURL() {
        let runtime = ProjectRuntime(status: .online(5173, "https://active-link.trycloudflare.com"), verified: false, healthChecked: true)
        XCTAssertTrue(runtime.needsAttention)
        XCTAssertTrue(runtime.status.isOnline)
        XCTAssertFalse(ProjectRuntime(status: runtime.status).needsAttention, "An initial pending check is not a failure")
    }
}

@MainActor
final class PublicHealthCheckTests: XCTestCase {
    func testFailedCheckCanRecoverOnTheSameURL() async {
        var response: Int? = 503
        let store = ProjectStore(loadFromDisk: false, publicStatus: { _ in response })
        let project = Project(name: "Fixture", path: "/tmp/fixture", framework: "Vite", packageManager: "npm", command: "npm run dev", port: 5173)
        store.projects = [project]
        store.runtime[project.id] = ProjectRuntime(status: .online(5173, "https://active-link.trycloudflare.com"))
        await store.recheckPublicLink(project)
        XCTAssertTrue(store.runtime[project.id]?.needsAttention == true)
        XCTAssertNotNil(store.runtime[project.id]?.message)
        response = 200
        await store.recheckPublicLink(project)
        XCTAssertTrue(store.runtime[project.id]?.verified == true)
        XCTAssertNil(store.runtime[project.id]?.message)
        XCTAssertEqual(store.url(project), "https://active-link.trycloudflare.com")
    }

    func testResponseFromAnOldProjectConfigurationIsIgnored() async {
        var resume: CheckedContinuation<Int?, Never>?
        let store = ProjectStore(loadFromDisk: false, publicStatus: { _ in
            await withCheckedContinuation { resume = $0 }
        })
        let project = Project(name: "Fixture", path: "/tmp/fixture", framework: "Vite", packageManager: "npm", command: "npm run dev", port: 5173)
        store.projects = [project]
        store.runtime[project.id] = ProjectRuntime(status: .online(5173, "https://active-link.trycloudflare.com"))
        let check = Task { await store.recheckPublicLink(project) }
        while resume == nil { await Task.yield() }
        store.projects[0].path = "/tmp/another-fixture"
        resume?.resume(returning: 200)
        await check.value
        XCTAssertFalse(store.runtime[project.id]?.healthChecked ?? true)
    }
}

@MainActor
final class ApplicationMonitorTests: XCTestCase {
    func testMonitoringHasOneLoopAndContinuesUntilItsOwnerStopsIt() async {
        var resume: CheckedContinuation<Void, Never>?
        var calls = 0
        let monitor = ApplicationMonitor(wait: {
            await withCheckedContinuation { resume = $0 }
        })
        monitor.start { calls += 1 }
        monitor.start { calls += 100 } // Another window must not create another loop.
        while resume == nil { await Task.yield() }
        XCTAssertEqual(calls, 1)
        let firstWait = resume
        resume = nil
        firstWait?.resume()
        while resume == nil { await Task.yield() }
        XCTAssertEqual(calls, 2)
        monitor.stop()
        resume?.resume()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(calls, 2)
    }
}

final class DependencyInstallControlTests: XCTestCase {
    func testCancelBeforeAttachWins() {
        let control = DependencyInstallControl()
        control.cancel()
        XCTAssertTrue(control.isCancelled)

        // Attaching after cancel must terminate immediately, not start waiting.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        XCTAssertNoThrow(try process.run())
        control.attach(process)
        process.waitUntilExit()
        XCTAssertFalse(process.isRunning)
    }

    func testCancelTerminatesARunningInstaller() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()

        let control = DependencyInstallControl()
        control.attach(process)
        XCTAssertFalse(control.isCancelled)
        control.cancel()
        process.waitUntilExit()

        XCTAssertFalse(process.isRunning)
        XCTAssertTrue(control.isCancelled)
    }

    func testDetachedProcessIsNotTerminatedByLateCancel() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.1"]
        try process.run()

        let control = DependencyInstallControl()
        control.attach(process)
        control.detach()
        process.waitUntilExit()
        control.cancel() // nothing left to terminate; must not crash
        XCTAssertTrue(control.isCancelled)
    }
}

final class LoggedProcessRunnerTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The installer and the build share one runner: its output must land in
    /// exactly the log path the caller asked for, with the exit status intact.
    func testRunnerWritesOutputOnlyToTheRequestedLog() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("install.log")
        let other = dir.appendingPathComponent("server.log")

        let result = await LoggedProcessRunner.run(
            shellArguments: ["-c", "echo installed-ok"],
            projectPath: dir.path,
            logPath: log.path,
            home: dir.path
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertNil(result.errorMessage)
        XCTAssertFalse(result.cancelled)
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("installed-ok"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
    }

    /// A production build keeps its `$ <command>` header in the build log.
    func testProductionBuildLogStartsWithTheCommandHeader() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("build.log")

        let result = await ProductionBuilder.run(
            command: "echo built-ok",
            projectPath: dir.path,
            logPath: log.path,
            home: dir.path
        )

        XCTAssertEqual(result.exitCode, 0)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("$ echo built-ok"))
        XCTAssertTrue(text.contains("built-ok"))
    }

    /// A cancelled control short-circuits before any process starts, so the
    /// log file is left untouched.
    func testCancelBeforeStartSkipsTheProcess() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("install.log")
        let control = DependencyInstallControl()
        control.cancel()

        let result = await LoggedProcessRunner.run(
            shellArguments: ["-c", "echo should-not-run"],
            projectPath: dir.path,
            logPath: log.path,
            home: dir.path,
            control: control
        )

        XCTAssertTrue(result.cancelled)
        XCTAssertNil(result.exitCode)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }
}
