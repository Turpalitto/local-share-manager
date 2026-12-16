import Foundation

/// How a project is published to the internet.
///
/// `quick` uses a Cloudflare Quick Tunnel: zero configuration, but the
/// `trycloudflare.com` address changes every time the tunnel restarts.
/// `custom` runs a named Cloudflare Tunnel with a token from the Cloudflare
/// dashboard, so the project keeps one stable HTTPS hostname forever.
enum TunnelMode {
    static let quick = "quick"
    static let custom = "custom"

    static func normalized(_ raw: String) -> String { raw == custom ? custom : quick }
}

/// Everything needed to launch one tunnel. Pure data so the command line can
/// be tested without launchd or the network.
struct TunnelLaunchPlan: Equatable, Sendable {
    /// argv for cloudflared (without the executable path).
    let program: [String]
    /// Address the tunnel will serve. `nil` for Quick Tunnels: cloudflared
    /// prints it to the log once Cloudflare provisions it.
    let stablePublicURL: String?
    /// Quick Tunnels must be polled for their URL; named tunnels already
    /// know their hostname.
    let requiresProvisionedURL: Bool
}

enum TunnelPlanner {
    /// `--protocol http2` avoids the QUIC/UDP idle timeouts that stalled large
    /// module transfers through the tunnel. `--http-host-header localhost`
    /// keeps Vite/Next dev servers from rejecting the public hostname.
    static let transportFlags = ["--no-autoupdate", "--protocol", "http2"]
    static let hostHeaderFlags = ["--http-host-header", "localhost"]

    static func plan(project: Project, port: Int, cloudflared: String, token: String?) -> TunnelLaunchPlan {
        switch TunnelMode.normalized(project.tunnelMode) {
        case TunnelMode.custom:
            let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var program = [cloudflared, "tunnel"] + transportFlags
            program += ["run", "--token", trimmed]
            let host = normalizeHostname(project.publicHostname)
            return TunnelLaunchPlan(
                program: program,
                stablePublicURL: host.map { "https://\($0)" },
                requiresProvisionedURL: false
            )
        default:
            let program = [cloudflared, "tunnel", "--url", "http://localhost:\(port)"] + hostHeaderFlags + transportFlags
            return TunnelLaunchPlan(program: program, stablePublicURL: nil, requiresProvisionedURL: true)
        }
    }

    /// `https://App.Example.com/` → `app.example.com`; nil when the value is
    /// not a usable public hostname.
    static func normalizeHostname(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty, value.count <= 253,
              value.range(of: #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    /// Why a custom-domain project cannot be published yet, or nil when ready.
    static func validationError(project: Project, token: String?) -> String? {
        guard TunnelMode.normalized(project.tunnelMode) == TunnelMode.custom else { return nil }
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { return "Укажите токен Cloudflare Tunnel в настройках проекта." }
        if normalizeHostname(project.publicHostname) == nil {
            return "Укажите доменное имя, например app.example.com, в настройках проекта."
        }
        return nil
    }
}
