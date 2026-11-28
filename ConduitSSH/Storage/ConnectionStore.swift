import Foundation
import SwiftUI

/// Saved connections and SSH keys. Metadata is persisted as JSON; secrets go to the Keychain.
@MainActor
final class ConnectionStore: ObservableObject {
    @Published private(set) var connections: [SSHConnection] = []
    @Published private(set) var keys: [SSHKeyItem] = []

    private let connectionsFile = "connections.json"
    private let keysFile = "keys.json"

    init() {
        connections = AppStorageLocation.load([SSHConnection].self, from: connectionsFile) ?? []
        keys = AppStorageLocation.load([SSHKeyItem].self, from: keysFile) ?? []
    }

    // MARK: Connections

    /// Distinct group names, sorted, with ungrouped ("") first.
    var groups: [String] {
        Array(Set(connections.map(\.group))).sorted { lhs, rhs in
            if lhs.isEmpty { return true }
            if rhs.isEmpty { return false }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    func connections(in group: String) -> [SSHConnection] {
        connections
            .filter { $0.group == group }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func connection(id: UUID) -> SSHConnection? {
        connections.first { $0.id == id }
    }

    /// Insert or update a connection. `password` nil leaves the stored password unchanged.
    func save(_ connection: SSHConnection, password: String?) throws {
        if let password {
            if password.isEmpty {
                KeychainService.delete(.password(connection: connection.id))
            } else {
                try KeychainService.set(password, for: .password(connection: connection.id))
            }
        }
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        persistConnections()
    }

    func delete(_ connection: SSHConnection) {
        KeychainService.delete(.password(connection: connection.id))
        connections.removeAll { $0.id == connection.id }
        // Connections that jumped through the deleted host now connect directly.
        for index in connections.indices where connections[index].jumpHostID == connection.id {
            connections[index].jumpHostID = nil
        }
        persistConnections()
    }

    // MARK: Jump hosts

    struct JumpChainError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let maxJumpHops = 8

    /// The jump hosts to go through to reach `connection`, first hop first.
    /// Empty when the connection is direct.
    func jumpChain(for connection: SSHConnection) throws -> [SSHConnection] {
        var chain: [SSHConnection] = []
        var visited: Set<UUID> = [connection.id]
        var nextID = connection.jumpHostID
        while let id = nextID {
            guard let hop = self.connection(id: id) else {
                throw JumpChainError(message: "The jump host for \"\(chain.last?.displayName ?? connection.displayName)\" no longer exists. Edit the connection to pick another.")
            }
            guard !visited.contains(id) else {
                throw JumpChainError(message: "The jump hosts form a loop at \"\(hop.displayName)\".")
            }
            guard chain.count < Self.maxJumpHops else {
                throw JumpChainError(message: "More than \(Self.maxJumpHops) jump hosts in a row.")
            }
            visited.insert(id)
            chain.insert(hop, at: 0)
            nextID = hop.jumpHostID
        }
        return chain
    }

    /// Connections that can be picked as the jump host for `connection` without creating a loop.
    func possibleJumpHosts(for connection: SSHConnection) -> [SSHConnection] {
        connections
            .filter { candidate in
                guard candidate.id != connection.id else { return false }
                // Reject candidates whose own chain already goes through `connection`.
                let chain = (try? jumpChain(for: candidate)) ?? []
                return !chain.contains { $0.id == connection.id }
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// "bastion → inner-jump", or nil for a direct connection.
    func jumpDescription(for connection: SSHConnection) -> String? {
        guard connection.jumpHostID != nil else { return nil }
        guard let chain = try? jumpChain(for: connection), !chain.isEmpty else { return "missing jump host" }
        return chain.map(\.displayName).joined(separator: " → ")
    }

    /// The `ssh` command line for a connection, including -J for jump hosts.
    func sshCommand(for connection: SSHConnection) -> String {
        func spec(_ c: SSHConnection) -> String {
            "\(c.username)@\(c.host)" + (c.port == 22 ? "" : ":\(c.port)")
        }
        var command = "ssh "
        if let chain = try? jumpChain(for: connection), !chain.isEmpty {
            command += "-J " + chain.map(spec).joined(separator: ",") + " "
        }
        if connection.port != 22 { command += "-p \(connection.port) " }
        command += "\(connection.username)@\(connection.host)"
        return command
    }

    func duplicate(_ connection: SSHConnection) {
        var copy = connection
        copy.id = UUID()
        copy.name = connection.displayName + " copy"
        copy.forwards = connection.forwards.map { var f = $0; f.id = UUID(); return f }
        if let password = try? KeychainService.string(for: .password(connection: connection.id)) {
            try? KeychainService.set(password, for: .password(connection: copy.id))
        }
        connections.append(copy)
        persistConnections()
    }

    func password(for connection: SSHConnection) -> String? {
        try? KeychainService.string(for: .password(connection: connection.id))
    }

    private func persistConnections() {
        AppStorageLocation.save(connections, to: connectionsFile)
    }

    // MARK: Keys

    func key(id: UUID?) -> SSHKeyItem? {
        guard let id else { return nil }
        return keys.first { $0.id == id }
    }

    /// Validate, then store a private key (and optional passphrase) in the Keychain.
    @discardableResult
    func importKey(name: String, privateKeyText: String, passphrase: String?) throws -> SSHKeyItem {
        let trimmedPassphrase = passphrase?.isEmpty == false ? passphrase : nil
        let parsed = try PrivateKeyParser.parse(privateKeyText, passphrase: trimmedPassphrase)
        let item = SSHKeyItem(
            name: name.isEmpty ? parsed.algorithm : name,
            algorithm: parsed.algorithm,
            publicKey: parsed.publicKey,
            fingerprint: parsed.fingerprint,
            hasPassphrase: trimmedPassphrase != nil
        )
        try KeychainService.set(privateKeyText, for: .privateKey(key: item.id))
        if let trimmedPassphrase {
            try KeychainService.set(trimmedPassphrase, for: .passphrase(key: item.id))
        }
        keys.append(item)
        persistKeys()
        return item
    }

    /// Create a new Ed25519 key pair and store it.
    @discardableResult
    func generateEd25519Key(name: String) throws -> SSHKeyItem {
        let comment = name.isEmpty ? "conduit-ssh" : name
        let pem = PrivateKeyParser.generateEd25519(comment: comment)
        return try importKey(name: name.isEmpty ? "ED25519 key" : name, privateKeyText: pem, passphrase: nil)
    }

    func renameKey(_ key: SSHKeyItem, to name: String) {
        guard let index = keys.firstIndex(where: { $0.id == key.id }) else { return }
        keys[index].name = name
        persistKeys()
    }

    func deleteKey(_ key: SSHKeyItem) {
        KeychainService.delete(.privateKey(key: key.id))
        KeychainService.delete(.passphrase(key: key.id))
        keys.removeAll { $0.id == key.id }
        for index in connections.indices where connections[index].keyID == key.id {
            connections[index].keyID = nil
        }
        persistKeys()
        persistConnections()
    }

    func connections(using key: SSHKeyItem) -> [SSHConnection] {
        connections.filter { $0.authMethod == .privateKey && $0.keyID == key.id }
    }

    private func persistKeys() {
        AppStorageLocation.save(keys, to: keysFile)
    }
}
