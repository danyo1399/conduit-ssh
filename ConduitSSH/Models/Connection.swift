import Foundation

/// How a saved connection authenticates. The secret itself (password or private
/// key) never lives in this struct; it is stored in the Keychain.
enum AuthMethod: String, Codable, CaseIterable, Identifiable {
    case password
    case privateKey

    var id: String { rawValue }

    var label: String {
        switch self {
        case .password: return "Password"
        case .privateKey: return "SSH Key"
        }
    }
}

/// A saved SSH host.
struct SSHConnection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var authMethod: AuthMethod = .password
    /// The `SSHKeyItem.id` used when `authMethod == .privateKey`.
    var keyID: UUID?
    /// Another saved connection to tunnel through, like OpenSSH's ProxyJump.
    /// The jump host may itself have a jump host, forming a chain.
    var jumpHostID: UUID?
    /// Optional folder name used to group connections in the sidebar.
    var group: String = ""
    /// Directory the file browser opens on connect. Empty means the login directory.
    var initialRemotePath: String = ""
    /// Port forwards started automatically when the connection opens (if `autoStart`).
    var forwards: [PortForward] = []
    /// Sent to the server as the TERM value for terminal sessions.
    var terminalType: String = "xterm-256color"
    var notes: String = ""

    var displayName: String {
        name.isEmpty ? "\(username.isEmpty ? "" : username + "@")\(host)" : name
    }

    var endpoint: String {
        port == 22 ? host : "\(host):\(port)"
    }

    var isValid: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && (1...65535).contains(port)
            && (authMethod == .password || keyID != nil)
    }

    // Decode tolerantly so older saved files keep loading as fields are added.
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        authMethod = try c.decodeIfPresent(AuthMethod.self, forKey: .authMethod) ?? .password
        keyID = try c.decodeIfPresent(UUID.self, forKey: .keyID)
        jumpHostID = try c.decodeIfPresent(UUID.self, forKey: .jumpHostID)
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        initialRemotePath = try c.decodeIfPresent(String.self, forKey: .initialRemotePath) ?? ""
        forwards = try c.decodeIfPresent([PortForward].self, forKey: .forwards) ?? []
        terminalType = try c.decodeIfPresent(String.self, forKey: .terminalType) ?? "xterm-256color"
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}
