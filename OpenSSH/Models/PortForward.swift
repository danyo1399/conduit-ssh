import Foundation

/// A port forwarding rule, mirroring OpenSSH's -L, -R and -D options.
struct PortForward: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        /// -L: listen on this Mac, connect to a host from the server.
        case local
        /// -R: listen on the server, connect to a host from this Mac.
        case remote
        /// -D: SOCKS5 proxy on this Mac, connections leave from the server.
        case dynamic

        var id: String { rawValue }

        var label: String {
            switch self {
            case .local: return "Local (-L)"
            case .remote: return "Remote (-R)"
            case .dynamic: return "Dynamic SOCKS (-D)"
            }
        }
    }

    var id = UUID()
    var kind: Kind = .local
    /// Address to listen on. For local/dynamic this is on the Mac, for remote it is on the server.
    var bindHost: String = "127.0.0.1"
    var bindPort: Int = 8080
    /// Destination host. Unused for dynamic forwards.
    var targetHost: String = "127.0.0.1"
    var targetPort: Int = 80
    /// Start this forward as soon as the connection is established.
    var autoStart: Bool = false
    var label: String = ""

    var summary: String {
        switch kind {
        case .local:
            return "\(bindHost):\(bindPort) → \(targetHost):\(targetPort)"
        case .remote:
            return "server \(bindHost):\(bindPort) → \(targetHost):\(targetPort)"
        case .dynamic:
            return "SOCKS5 on \(bindHost):\(bindPort)"
        }
    }

    var isValid: Bool {
        let portsOK = (0...65535).contains(bindPort) && (kind == .dynamic || (1...65535).contains(targetPort))
        let hostsOK = !bindHost.isEmpty && (kind == .dynamic || !targetHost.isEmpty)
        return portsOK && hostsOK
    }
}
