import Foundation
import SwiftUI
import NIOCore
import NIOSSH
import Citadel

/// Asked when a password connection has no password saved in the Keychain.
struct PasswordRequest: Identifiable {
    let id = UUID()
    let prompt: String
    let continuation: CheckedContinuation<(password: String, save: Bool)?, Never>
}

/// One live SSH connection. Terminals, the file browser and port forwards all
/// share the single underlying SSH transport.
@MainActor
final class SSHSession: ObservableObject, Identifiable {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        case disconnected

        var isActive: Bool {
            self == .connecting || self == .connected
        }
    }

    let id: UUID
    @Published private(set) var connection: SSHConnection
    @Published private(set) var state: State = .idle
    @Published var terminals: [TerminalSession] = []
    @Published var selectedTerminalID: UUID?
    @Published var hostKeyChallenge: HostKeyChallenge?
    @Published var passwordRequest: PasswordRequest?

    private(set) var client: SSHClient?
    /// Clients for the jump hosts, first hop first. The target client runs over the last one.
    private var jumpClients: [SSHClient] = []
    /// While connecting through jump hosts: the hop currently being connected.
    @Published private(set) var connectingHop: String?
    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?
    private weak var store: ConnectionStore?

    lazy var fileBrowser = FileBrowserModel(session: self)
    lazy var forwards = PortForwardManager(session: self)

    init(connection: SSHConnection, store: ConnectionStore) {
        self.id = connection.id
        self.connection = connection
        self.store = store
    }

    var statusText: String {
        switch state {
        case .idle: return "Not connected"
        case .connecting:
            if let hop = connectingHop { return "Connecting to \(hop)…" }
            return "Connecting…"
        case .connected: return "Connected"
        case .failed(let message): return message
        case .disconnected: return "Disconnected"
        }
    }

    /// Picks up edits made to the saved connection (used on the next connect).
    func update(connection: SSHConnection) {
        self.connection = connection
        forwards.syncRules(from: connection)
    }

    // MARK: Connect / disconnect

    func connect() async {
        guard !state.isActive else { return }
        state = .connecting

        do {
            guard let store else { throw SessionError("The connection list is unavailable.") }
            let hops = try store.jumpChain(for: connection)
            let (client, jumpClients) = try await connectChain(hops: hops)
            connectingHop = nil
            self.client = client
            self.jumpClients = jumpClients
            client.onDisconnect { [weak self] in
                Task { @MainActor in self?.handleRemoteDisconnect() }
            }
            state = .connected

            // Terminals left over from a dropped connection cannot be revived.
            terminals.removeAll { !$0.isRunning }
            if let selected = selectedTerminalID, !terminals.contains(where: { $0.id == selected }) {
                selectedTerminalID = nil
            }
            forwards.syncRules(from: connection)
            forwards.startAutoStartForwards()
            // Transfers queued while disconnected can start now.
            TransferQueue.shared.schedule()
            if terminals.isEmpty {
                openTerminal()
            }
        } catch is CancellationError {
            client = nil
            connectingHop = nil
            state = .idle
        } catch {
            client = nil
            connectingHop = nil
            state = .failed(ErrorDescription.describe(error))
        }
    }

    /// Connects to each jump host in turn, opening the next hop as a direct-tcpip
    /// channel through the previous one (ProxyJump), and finally the target.
    private func connectChain(hops: [SSHConnection]) async throws -> (SSHClient, [SSHClient]) {
        var opened: [SSHClient] = []
        do {
            for hop in hops + [connection] {
                let isTarget = hop.id == connection.id
                if !hops.isEmpty {
                    connectingHop = isTarget ? hop.displayName : "jump host \(hop.displayName)"
                }
                let settings = try await makeSettings(for: hop)
                let next: SSHClient
                do {
                    if let previous = opened.last {
                        next = try await previous.jump(to: settings)
                    } else {
                        next = try await SSHClient.connect(to: settings)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch where !hops.isEmpty {
                    let role = isTarget ? hop.displayName : "Jump host \(hop.displayName)"
                    throw SessionError("\(role): \(ErrorDescription.describe(error))")
                }
                opened.append(next)
            }
        } catch {
            for client in opened.reversed() {
                try? await client.close()
            }
            throw error
        }
        let target = opened.removeLast()
        return (target, opened)
    }

    private func makeSettings(for hop: SSHConnection) async throws -> SSHClientSettings {
        let auth = try await makeAuthenticationMethod(for: hop)
        let verifier = HostKeyVerifier(host: hop.host, port: hop.port) { [weak self] challenge in
            guard let self else { return false }
            return await self.askToTrust(challenge)
        }
        var settings = SSHClientSettings(
            host: hop.host,
            port: hop.port,
            authenticationMethod: { auth },
            hostKeyValidator: .custom(verifier)
        )
        // Adds ssh-rsa host keys / RSA auth, AES128-CTR and DH group 14 for older servers.
        settings.algorithms = .all
        settings.connectTimeout = .seconds(15)
        return settings
    }

    private func closeJumpClients() async {
        let clients = jumpClients
        jumpClients = []
        for client in clients.reversed() {
            try? await client.close()
        }
    }

    func disconnect() async {
        let client = self.client
        self.client = nil
        forwards.stopAll()
        TransferQueue.shared.connectionDidClose(id, userInitiated: true)
        fileBrowser.reset()
        for terminal in terminals {
            terminal.close()
        }
        terminals.removeAll()
        selectedTerminalID = nil
        state = .disconnected
        try? await client?.close()
        await closeJumpClients()
    }

    private func handleRemoteDisconnect() {
        guard client != nil else { return } // we initiated it
        client = nil
        forwards.stopAll()
        TransferQueue.shared.connectionDidClose(id, userInitiated: false)
        fileBrowser.reset()
        for terminal in terminals {
            terminal.markDisconnected()
        }
        state = .failed(jumpClients.isEmpty ? "Connection closed by the server." : "Connection closed by the server or a jump host.")
        Task { await closeJumpClients() }
    }

    // MARK: Terminals

    func openTerminal() {
        guard let client, state == .connected else { return }
        let terminal = TerminalSession(
            client: client,
            terminalType: connection.terminalType,
            title: "\(connection.displayName) \(terminals.count + 1)"
        )
        terminals.append(terminal)
        selectedTerminalID = terminal.id
        terminal.start()
    }

    func closeTerminal(_ terminal: TerminalSession) {
        terminal.close()
        terminals.removeAll { $0.id == terminal.id }
        if selectedTerminalID == terminal.id {
            selectedTerminalID = terminals.last?.id
        }
    }

    // MARK: Authentication

    private func makeAuthenticationMethod(for hop: SSHConnection) async throws -> SSHAuthenticationMethod {
        let username = hop.username
        switch hop.authMethod {
        case .password:
            if let saved = store?.password(for: hop), !saved.isEmpty {
                return .passwordBased(username: username, password: saved)
            }
            guard let answer = await askForPassword(for: hop) else {
                throw CancellationError()
            }
            if answer.save {
                // Save onto the stored copy so unrelated fields are not overwritten.
                let stored = store?.connection(id: hop.id) ?? hop
                try? store?.save(stored, password: answer.password)
            }
            return .passwordBased(username: username, password: answer.password)

        case .privateKey:
            guard let keyID = hop.keyID, let key = store?.key(id: keyID) else {
                throw SessionError("No SSH key is selected for \"\(hop.displayName)\".")
            }
            guard let text = try KeychainService.string(for: .privateKey(key: keyID)) else {
                throw SessionError("The private key \"\(key.name)\" is missing from the Keychain.")
            }
            let passphrase = try KeychainService.string(for: .passphrase(key: keyID))
            let parsed = try PrivateKeyParser.parse(text, passphrase: passphrase)
            return parsed.authenticationMethod(username)
        }
    }

    private func askForPassword(for hop: SSHConnection) async -> (password: String, save: Bool)? {
        let isJumpHost = hop.id != connection.id
        let prompt = "Password for \(hop.username)@\(hop.endpoint)" + (isJumpHost ? " (jump host)" : "")
        return await withCheckedContinuation { continuation in
            passwordRequest = PasswordRequest(prompt: prompt, continuation: continuation)
        }
    }

    func answerPasswordRequest(password: String?, save: Bool) {
        guard let request = passwordRequest else { return }
        passwordRequest = nil
        if let password {
            request.continuation.resume(returning: (password, save))
        } else {
            request.continuation.resume(returning: nil)
        }
    }

    // MARK: Host keys

    private func askToTrust(_ challenge: HostKeyChallenge) async -> Bool {
        // Only one prompt at a time per session.
        if let pending = hostKeyContinuation {
            pending.resume(returning: false)
        }
        return await withCheckedContinuation { continuation in
            hostKeyContinuation = continuation
            hostKeyChallenge = challenge
        }
    }

    func answerHostKeyChallenge(trust: Bool) {
        hostKeyChallenge = nil
        let continuation = hostKeyContinuation
        hostKeyContinuation = nil
        continuation?.resume(returning: trust)
    }
}

struct SessionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Owns the live sessions, one per saved connection.
@MainActor
final class SessionManager: ObservableObject {
    /// Not @Published: sessions are created lazily from view bodies, where publishing
    /// synchronously is not allowed. Observers are notified on the next run loop turn.
    private var sessions: [UUID: SSHSession] = [:]

    func session(for connection: SSHConnection, store: ConnectionStore) -> SSHSession {
        if let existing = sessions[connection.id] {
            return existing
        }
        let session = SSHSession(connection: connection, store: store)
        sessions[connection.id] = session
        DispatchQueue.main.async { [weak self] in
            self?.objectWillChange.send()
        }
        return session
    }

    func existingSession(for id: UUID) -> SSHSession? {
        sessions[id]
    }

    func connectionDidChange(_ connection: SSHConnection) {
        sessions[connection.id]?.update(connection: connection)
    }

    func remove(_ connectionID: UUID) async {
        objectWillChange.send()
        if let session = sessions.removeValue(forKey: connectionID) {
            await session.disconnect()
        }
    }

    func disconnectAll() async {
        for session in sessions.values {
            await session.disconnect()
        }
    }
}
