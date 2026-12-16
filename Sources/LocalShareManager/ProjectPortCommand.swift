import Foundation

/// Values the editor can offer. Detection is a guess, and a wrong framework or
/// package manager used to be unfixable without deleting the project.
enum ProjectCatalog {
    static let frameworks = [
        "Vite", "Next.js", "Astro", "Nuxt", "SvelteKit", "Vue", "React", "Node.js",
        "Flutter Web", "Django", "FastAPI", "Flask", "Python", "Local website", "Custom"
    ]
    static let packageManagers = ["npm", "pnpm", "yarn", "bun", "Flutter", "Python"]

    static func frameworks(including current: String) -> [String] {
        frameworks.contains(current) ? frameworks : frameworks + [current]
    }
    static func packageManagers(including current: String) -> [String] {
        packageManagers.contains(current) ? packageManagers : packageManagers + [current]
    }
}

enum ProjectPortAllocator {
    static func isValid(_ port: Int) -> Bool { (1...65535).contains(port) }
    static func clamped(_ port: Int) -> Int { min(max(port, 1), 65535) }

    static func firstAvailable(preferred: Int, inUse: Set<Int>, searchCount: Int = 100) -> Int? {
        guard searchCount > 0 else { return nil }
        let start = clamped(preferred)
        let offset = min(searchCount - 1, 65535 - start)
        let end = start + offset
        return (start...end).first(where: { !inUse.contains($0) })
    }

    /// Returns the closest listener from the requested port window. A process
    /// can expose several TCP ports, so never substitute its first listener
    /// (which could be a debugger or another unrelated service).
    static func closestListeningPort(_ ports: [Int], preferred: Int, in range: ClosedRange<Int>) -> Int? {
        let target = min(max(preferred, range.lowerBound), range.upperBound)
        return Set(ports).filter { range.contains($0) }.min { lhs, rhs in
            let leftDistance = lhs >= target ? lhs - target : target - lhs
            let rightDistance = rhs >= target ? rhs - target : target - rhs
            return leftDistance == rightDistance ? lhs < rhs : leftDistance < rightDistance
        }
    }
}

enum PackageManagerCommand {
    /// Returns fixed argv for dependency installation. Package-manager names
    /// come from persisted project data, so callers must not interpolate them
    /// into a shell command without validating them first.
    static func installArguments(for packageManager: String) -> [String]? {
        switch packageManager {
        case "npm", "pnpm", "yarn", "bun":
            return [packageManager, "install"]
        default:
            return nil
        }
    }
}

enum ProjectPortCommand {
    static func applying(port: Int, to command: String, framework: String, packageManager: String) -> String {
        var result = command

        switch framework {
        case "Flutter Web":
            result = replaceFlag("--web-port", port, in: result)
        case "Django":
            let hostPattern = #"(\brunserver\s+\S+:)\d+"#
            let plainPattern = #"(\brunserver\s+)\d+"#
            if result.range(of: hostPattern, options: .regularExpression) != nil {
                result = replacing(hostPattern, in: result, with: "$1\(port)")
            } else {
                result = replacing(plainPattern, in: result, with: "$1\(port)")
            }
        case "FastAPI", "Flask":
            result = replaceFlag("--port", port, in: result)
        case "Local website", "Python":
            // Generic Python projects are detected as `python3 -m http.server 8000`;
            // without rewriting the argument the allocated port was ignored.
            result = replacing(#"(http\.server\s+)\d+"#, in: result, with: "$1\(port)")
        default:
            result = applyingNodePort(port, to: result, framework: framework, packageManager: packageManager)
        }

        return applyingEnvironmentPort(port, to: result)
    }

    private static func applyingNodePort(_ port: Int, to command: String, framework: String, packageManager: String) -> String {
        let supportedFrameworks: Set<String> = ["Vite", "Next.js", "Astro", "Nuxt", "SvelteKit", "Vue", "React"]
        guard supportedFrameworks.contains(framework) else { return command }

        let pattern = #"--port(?:=|\s+)\d+|-p\s+\d+"#
        if command.range(of: pattern, options: .regularExpression) != nil {
            return replacing(pattern, in: command, with: "--port \(port)")
        }

        let usesNpmStyleForwarding = ["npm", "pnpm", "bun"].contains(packageManager)
        if usesNpmStyleForwarding && !command.contains(" -- ") {
            return command + " -- --port \(port)"
        }
        return command + " --port \(port)"
    }

    private static func applyingEnvironmentPort(_ port: Int, to command: String) -> String {
        let assignment = #"(?<![A-Za-z0-9_])PORT=\d+"#
        if command.range(of: assignment, options: .regularExpression) != nil {
            return replacing(assignment, in: command, with: "PORT=\(port)")
        }
        return "export PORT=\(port); \(command)"
    }

    private static func replaceFlag(_ flag: String, _ port: Int, in command: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: flag)
        let pattern = "\(escaped)(?:=|\\s+)\\d+"
        if command.range(of: pattern, options: .regularExpression) != nil {
            return replacing(pattern, in: command, with: "\(flag) \(port)")
        }
        return command + " \(flag) \(port)"
    }

    private static func replacing(_ pattern: String, in value: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..., in: value)
        return regex.stringByReplacingMatches(in: value, range: range, withTemplate: template)
    }
}
