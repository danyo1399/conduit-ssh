import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Citadel

/// Runs the port forwards for one session.
@MainActor
final class PortForwardManager: ObservableObject {
    enum Status: Equatable {
        case stopped
        case starting
        case running
        case failed(String)

        var isActive: Bool { self == .starting || self == .running }
    }

    /// A forwarding rule plus its runtime state.
    struct Item: Identifiable {
        var rule: PortForward
        var status: Status = .stopped
        var activeConnections = 0
        var id: UUID { rule.id }
    }

    @Published private(set) var items: [Item] = []

    private unowned let session: SSHSession
    private var listeners: [UUID: Channel] = [:]
    private var remoteTasks: [UUID: Task<Void, Never>] = [:]

    init(session: SSHSession) {
        self.session = session
    }

    /// Keep the list in step with the saved connection, preserving the state of running forwards.
    func syncRules(from connection: SSHConnection) {
        var updated: [Item] = []
        for rule in connection.forwards {
            if var existing = items.first(where: { $0.id == rule.id }) {
                if existing.status.isActive && existing.rule != rule {
                    stop(id: rule.id)
                    existing.status = .stopped
                }
                existing.rule = rule
                updated.append(existing)
            } else {
                updated.append(Item(rule: rule))
            }
        }
        // Forwards removed from the connection are stopped.
        for item in items where !updated.contains(where: { $0.id == item.id }) {
            stop(id: item.id)
        }
        items = updated
    }

    func startAutoStartForwards() {
        for item in items where item.rule.autoStart && !item.status.isActive {
            start(id: item.id)
        }
    }

    func toggle(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if item.status.isActive {
            stop(id: id)
        } else {
            start(id: id)
        }
    }

    func start(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard let client = session.client else {
            items[index].status = .failed("Not connected")
            return
        }
        let rule = items[index].rule
        guard rule.isValid else {
            items[index].status = .failed("Invalid forward settings")
            return
        }
        items[index].status = .starting

        switch rule.kind {
        case .local, .dynamic:
            Task {
                do {
                    let channel = try await self.bindListener(rule: rule, client: client)
                    self.listeners[id] = channel
                    self.setStatus(id, .running)
                    channel.closeFuture.whenComplete { _ in
                        Task { @MainActor in
                            if self.listeners[id] === channel {
                                self.listeners[id] = nil
                                if self.status(of: id) == .running { self.setStatus(id, .stopped) }
                            }
                        }
                    }
                } catch {
                    self.setStatus(id, .failed(Self.describeBindError(error, rule: rule)))
                }
            }

        case .remote:
            remoteTasks[id] = Task {
                do {
                    try await client.runRemotePortForward(
                        host: rule.bindHost,
                        port: rule.bindPort,
                        forwardingTo: rule.targetHost,
                        port: rule.targetPort,
                        onOpen: { _ in
                            await MainActor.run { self.setStatus(id, .running) }
                        }
                    )
                    self.setStatus(id, .stopped)
                } catch is CancellationError {
                    self.setStatus(id, .stopped)
                } catch {
                    if Task.isCancelled {
                        self.setStatus(id, .stopped)
                    } else if let clientError = error as? SSHClientError, clientError == .channelCreationFailed {
                        self.setStatus(id, .failed("The server refused the remote forward (is the port in use, or AllowTcpForwarding disabled?)"))
                    } else {
                        self.setStatus(id, .failed(ErrorDescription.describe(error)))
                    }
                }
                self.remoteTasks[id] = nil
            }
        }
    }

    func stop(id: UUID) {
        if let channel = listeners.removeValue(forKey: id) {
            channel.close(promise: nil)
        }
        if let task = remoteTasks.removeValue(forKey: id) {
            task.cancel()
        }
        setStatus(id, .stopped)
    }

    func stopAll() {
        for id in Array(listeners.keys) + Array(remoteTasks.keys) {
            stop(id: id)
        }
        for index in items.indices {
            items[index].status = .stopped
            items[index].activeConnections = 0
        }
    }

    var runningCount: Int {
        items.filter { $0.status == .running }.count
    }

    // MARK: Helpers

    private func status(of id: UUID) -> Status? {
        items.first { $0.id == id }?.status
    }

    private func setStatus(_ id: UUID, _ status: Status) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].status = status
        if !status.isActive { items[index].activeConnections = 0 }
    }

    private func adjustConnections(_ id: UUID, by delta: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].activeConnections = max(0, items[index].activeConnections + delta)
    }

    private static func describeBindError(_ error: Error, rule: PortForward) -> String {
        if let ioError = error as? IOError, ioError.errnoCode == EADDRINUSE {
            return "Port \(rule.bindPort) is already in use on this Mac."
        }
        if let ioError = error as? IOError, ioError.errnoCode == EACCES {
            return "Not allowed to listen on port \(rule.bindPort). Ports below 1024 need root."
        }
        return ErrorDescription.describe(error)
    }

    /// Listen on the Mac. Every accepted socket is glued to a new SSH direct-tcpip channel
    /// (local forward), or first goes through a SOCKS5 handshake (dynamic forward).
    private func bindListener(rule: PortForward, client: SSHClient) async throws -> Channel {
        let id = rule.id
        // Use the SSH connection's event loop for all channels so the glue handlers
        // never cross threads.
        let eventLoop = client.eventLoop

        let onOpen: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.adjustConnections(id, by: 1) }
        }
        let onClose: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.adjustConnections(id, by: -1) }
        }

        let bootstrap = ServerBootstrap(group: eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { inbound in
                onOpen()
                inbound.closeFuture.whenComplete { _ in onClose() }
                let originator = inbound.remoteAddress ?? (try? SocketAddress(ipAddress: "127.0.0.1", port: 0))

                switch rule.kind {
                case .dynamic:
                    let socks = SOCKS5Handler { host, port, glue in
                        try await Self.openDirectTCPIP(
                            client: client, host: host, port: port, originator: originator, glue: glue
                        )
                    }
                    return inbound.eventLoop.makeCompletedFuture {
                        try inbound.pipeline.syncOperations.addHandler(socks)
                    }

                case .local, .remote:
                    let (localGlue, sshGlue) = GlueHandler.matchedPair()
                    do {
                        try inbound.pipeline.syncOperations.addHandler(localGlue)
                    } catch {
                        return inbound.eventLoop.makeFailedFuture(error)
                    }
                    // The accepted socket is not read from until this future completes,
                    // so nothing is lost while the SSH channel opens.
                    let ready = inbound.eventLoop.makePromise(of: Void.self)
                    ready.completeWithTask {
                        try await Self.openDirectTCPIP(
                            client: client,
                            host: rule.targetHost,
                            port: rule.targetPort,
                            originator: originator,
                            glue: sshGlue
                        )
                    }
                    return ready.futureResult
                }
            }

        return try await bootstrap.bind(host: rule.bindHost, port: rule.bindPort).get()
    }

    nonisolated private static func openDirectTCPIP(
        client: SSHClient,
        host: String,
        port: Int,
        originator: SocketAddress?,
        glue: GlueHandler
    ) async throws {
        let originatorAddress = try originator ?? SocketAddress(ipAddress: "127.0.0.1", port: 0)
        _ = try await client.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: host,
                targetPort: port,
                originatorAddress: originatorAddress
            )
        ) { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(glue)
            }
        }
    }
}
