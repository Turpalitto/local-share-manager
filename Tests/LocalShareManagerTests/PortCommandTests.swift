import XCTest
@testable import LocalShareManager

final class PortCommandTests: XCTestCase {
    private func apply(_ port: Int, _ command: String, framework: String, pm: String = "npm") -> String {
        ProjectPortCommand.applying(port: port, to: command, framework: framework, packageManager: pm)
    }

    // MARK: Node frameworks

    func testViteAppendsPortFlagAndEnv() {
        let result = apply(5174, "npm run dev -- --host 0.0.0.0", framework: "Vite")
        XCTAssertTrue(result.contains("--port 5174"), result)
        XCTAssertTrue(result.contains("PORT=5174"), result)
    }

    func testViteReplacesExistingPortFlag() {
        let result = apply(4000, "npm run dev -- --port 5173", framework: "Vite")
        XCTAssertFalse(result.contains("5173"), result)
        XCTAssertTrue(result.contains("--port 4000"), result)
        // No duplicate port flags.
        XCTAssertEqual(result.components(separatedBy: "--port 4000").count - 1, 1, result)
    }

    func testViteShortPortFlagIsReplaced() {
        let result = apply(4000, "npm run dev -p 5173", framework: "Vite")
        XCTAssertFalse(result.contains("5173"), result)
        XCTAssertTrue(result.contains("--port 4000"), result)
    }

    func testYarnCommandGetsDoubleDashStylePort() {
        // yarn forwards args without "--"; adding "--" breaks yarn classic.
        let result = apply(4100, "yarn dev --host 0.0.0.0", framework: "Vue", pm: "yarn")
        XCTAssertTrue(result.contains("--port 4100"), result)
        XCTAssertFalse(result.contains("-- --port"), result)
    }

    func testNpmWithoutExistingSeparatorGetsSeparator() {
        let result = apply(4100, "npm run dev", framework: "React")
        XCTAssertTrue(result.contains("npm run dev -- --port 4100"), result)
    }

    func testEnvironmentPortIsReplacedNotDuplicated() {
        let result = apply(6000, "PORT=3000 npm run dev", framework: "Vite")
        XCTAssertFalse(result.contains("PORT=3000"), result)
        XCTAssertEqual(result.components(separatedBy: "PORT=").count - 1, 1, result)
        XCTAssertTrue(result.hasPrefix("PORT=6000 "), result)
    }

    func testEnvironmentPortIsPrependedWhenAbsent() {
        let result = apply(6000, "npm run dev", framework: "Vite")
        XCTAssertTrue(result.hasPrefix("export PORT=6000; "), result)
    }

    func testNextJsKeepsHostnameFlag() {
        let result = apply(3333, "npm run dev -- --hostname 0.0.0.0", framework: "Next.js")
        XCTAssertTrue(result.contains("--hostname 0.0.0.0"), result)
        XCTAssertTrue(result.contains("--port 3333"), result)
    }

    func testAstroSvelteNuxtShareNodePath() {
        for framework in ["Astro", "SvelteKit", "Nuxt"] {
            let result = apply(4500, "npm run dev", framework: framework)
            XCTAssertTrue(result.contains("--port 4500"), "\(framework): \(result)")
        }
    }

    func testUnknownFrameworkOnlyGetsEnvironmentPort() {
        let result = apply(4500, "npm run dev", framework: "Custom")
        XCTAssertFalse(result.contains("--port 4500"), result)
        XCTAssertTrue(result.contains("PORT=4500"), result)
    }

    // MARK: Flutter

    func testFlutterWebPortFlag() {
        let result = apply(5001, "flutter run -d web-server --web-hostname 0.0.0.0 --web-port 5000", framework: "Flutter Web", pm: "Flutter")
        XCTAssertFalse(result.contains("--web-port 5000"), result)
        XCTAssertTrue(result.contains("--web-port 5001"), result)
    }

    func testFlutterAppendsFlagWhenMissing() {
        let result = apply(5001, "flutter run -d web-server", framework: "Flutter Web", pm: "Flutter")
        XCTAssertTrue(result.hasSuffix("--web-port 5001"), result)
    }

    // MARK: Python

    func testDjangoHostPortSyntax() {
        let result = apply(8080, "python3 manage.py runserver 0.0.0.0:8000", framework: "Django", pm: "Python")
        XCTAssertTrue(result.contains("runserver 0.0.0.0:8080"), result)
        XCTAssertFalse(result.contains(":8000"), result)
    }

    func testDjangoPlainPortSyntax() {
        let result = apply(8080, "python3 manage.py runserver 8000", framework: "Django", pm: "Python")
        XCTAssertTrue(result.contains("runserver 8080"), result)
    }

    func testFastAPIPortFlag() {
        let result = apply(8081, "python3 -m uvicorn main:app --host 0.0.0.0 --port 8000", framework: "FastAPI", pm: "Python")
        XCTAssertTrue(result.contains("--port 8081"), result)
        XCTAssertFalse(result.contains("--port 8000"), result)
    }

    func testFlaskPortFlag() {
        let result = apply(5001, "python3 -m flask run --host 0.0.0.0 --port 5000", framework: "Flask", pm: "Python")
        XCTAssertTrue(result.contains("--port 5001"), result)
    }

    func testPlainHTTPServerPort() {
        let result = apply(8090, "python3 -m http.server 8000 --bind 0.0.0.0", framework: "Local website", pm: "Python")
        XCTAssertTrue(result.contains("http.server 8090"), result)
        XCTAssertTrue(result.contains("PORT=8090"), result)
    }

    // MARK: Idempotence

    func testApplyingTwiceIsStable() {
        let once = apply(4173, "npm run dev -- --host 0.0.0.0", framework: "Vite")
        let twice = apply(4173, once, framework: "Vite")
        XCTAssertEqual(once, twice)
    }

    func testPortChangeReplacesPreviousRewrite() {
        let first = apply(4173, "npm run dev -- --host 0.0.0.0", framework: "Vite")
        let second = apply(4174, first, framework: "Vite")
        XCTAssertFalse(second.contains("4173"), second)
        XCTAssertTrue(second.contains("4174"), second)
    }
}
