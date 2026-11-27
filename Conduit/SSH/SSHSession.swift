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
    private var hostKeyContinuation: CheckedContinuation<Bool, Never>?
    private weak var store: ConnectionStore?

    lazy var fileBrowser = FileBrowserModel(session: self)
    lazy var forwards = PortForwardManager(session: self)
    let transfers = TransferManager()

    init(connection: SSHConnection, store: ConnectionStore) {
        self.id = connection.id
        self.connection = connection
        self.store = store
    }

    var statusText: String {
        switch state {
        case .idle: return "Not connected"
        case .connecting: return "Connecting…"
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
            let auth = try await makeAuthenticationMethod()
            let verifier = HostKeyVerifier(host: connection.host, port: connection.port) { [weak self] challenge in
                guard let self else { return false }
                return await self.askToTrust(challenge)
            }

            var settings = SSHClientSettings(
                host: connection.host,
                port: connection.port,
                authenticationMethod: { auth },
                hostKeyValidator: .custom(verifier)
            )
            // Adds ssh-rsa host keys / RSA auth, AES128-CTR and DH group 14 for older servers.
            settings.algorithms = .all
            settings.connectTimeout = .seconds(15)

            let client = try await SSHClient.connect(to: settings)
            self.client = client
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
            if terminals.isEmpty {
                openTerminal()
            }
        } catch is CancellationError {
            client = nil
            state = .idle
        } catch {
            client = nil
            state = .failed(ErrorDescription.describe(error))
        }
    }

    func disconnect() async {
        let client = self.client
        self.client = nil
        forwards.stopAll()
        fileBrowser.reset()
        transfers.cancelAll()
        for terminal in terminals {
            terminal.close()
        }
        terminals.removeAll()
        selectedTerminalID = nil
        state = .disconnected
        try? await client?.close()
    }

    private func handleRemoteDisconnect() {
        guard client != nil else { return } // we initiated it
        client = nil
        forwards.stopAll()
        fileBrowser.reset()
        transfers.cancelAll()
        for terminal in terminals {
            terminal.markDisconnected()
        }
        state = .failed("Connection closed by the server.")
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

    private func makeAuthenticationMethod() async throws -> SSHAuthenticationMethod {
        let username = connection.username
        switch connection.authMethod {
        case .password:
            if let saved = store?.password(for: connection), !saved.isEmpty {
                return .passwordBased(username: username, password: saved)
            }
            guard let answer = await askForPassword() else {
                throw CancellationError()
            }
            if answer.save {
                try? store?.save(connection, password: answer.password)
            }
            return .passwordBased(username: username, password: answer.password)

        case .privateKey:
            guard let keyID = connection.keyID, let key = store?.key(id: keyID) else {
                throw SessionError("No SSH key is selected for this connection.")
            }
            guard let text = try KeychainService.string(for: .privateKey(key: keyID)) else {
                throw SessionError("The private key \"\(key.name)\" is missing from the Keychain.")
            }
            let passphrase = try KeychainService.string(for: .passphrase(key: keyID))
            let parsed = try PrivateKeyParser.parse(text, passphrase: passphrase)
            return parsed.authenticationMethod(username)
        }
    }

    private func askForPassword() async -> (password: String, save: Bool)? {
        let prompt = "Password for \(connection.username)@\(connection.endpoint)"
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
