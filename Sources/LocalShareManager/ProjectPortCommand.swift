import Foundation

enum ProjectPortAllocator {
    static func firstAvailable(preferred: Int, inUse: Set<Int>, searchCount: Int = 100) -> Int? {
        guard searchCount > 0 else { return nil }
        let start = min(max(preferred, 1), 65535)
        let end = min(start + searchCount - 1, 65535)
        return (start...end).first(where: { !inUse.contains($0) })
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
        case "Local website":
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
