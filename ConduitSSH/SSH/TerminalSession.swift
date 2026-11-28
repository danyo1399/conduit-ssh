import AppKit
import Foundation
import NIOCore
import NIOSSH
import Citadel
import SwiftTerm

/// An interactive shell on a PTY channel, rendered by a SwiftTerm `TerminalView`.
/// The view is owned here (not by SwiftUI) so scrollback survives tab switches.
@MainActor
final class TerminalSession: ObservableObject, Identifiable {
    let id = UUID()
    @Published var title: String
    @Published private(set) var isRunning = false
    @Published private(set) var statusMessage: String?

    let terminalView: TerminalView
    private let client: SSHClient
    private let terminalType: String
    private let bridge: TerminalDelegateBridge
    private var task: Task<Void, Never>?

    init(client: SSHClient, terminalType: String, title: String) {
        self.client = client
        self.terminalType = terminalType.isEmpty ? "xterm-256color" : terminalType
        self.title = title

        let preferences = TerminalPreferences.current
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), font: preferences.font)
        view.optionAsMetaKey = preferences.optionAsMeta
        view.nativeBackgroundColor = preferences.background
        view.nativeForegroundColor = preferences.foreground
        view.caretColor = preferences.foreground.withAlphaComponent(0.8)
        self.terminalView = view

        self.bridge = TerminalDelegateBridge()
        view.terminalDelegate = bridge
        bridge.onTitle = { [weak self] newTitle in
            guard !newTitle.isEmpty else { return }
            self?.title = newTitle
        }
    }

    func start() {
        guard task == nil else { return }
        isRunning = true
        statusMessage = nil

        let terminal = terminalView.getTerminal()
        let cols = max(terminal.cols, 20)
        let rows = max(terminal.rows, 5)
        let events = bridge.events
        let client = self.client
        let terminalType = self.terminalType
        let view = terminalView

        task = Task { [weak self] in
            var exitMessage = "Session ended."
            do {
                let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                    wantReply: true,
                    term: terminalType,
                    terminalCharacterWidth: cols,
                    terminalRowHeight: rows,
                    terminalPixelWidth: 0,
                    terminalPixelHeight: 0,
                    terminalModes: SSHTerminalModes([:])
                )
                try await client.withPTY(request) { inbound, outbound in
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        // Server -> terminal.
                        group.addTask {
                            for try await output in inbound {
                                let bytes: [UInt8]
                                switch output {
                                case .stdout(let buffer), .stderr(let buffer):
                                    bytes = Array(buffer.readableBytesView)
                                }
                                await MainActor.run {
                                    view.feed(byteArray: bytes[...])
                                }
                            }
                        }
                        // Keyboard / resize -> server.
                        group.addTask {
                            for await event in events {
                                switch event {
                                case .input(let bytes):
                                    try await outbound.write(ByteBuffer(bytes: bytes))
                                case .resize(let cols, let rows):
                                    try await outbound.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
                                }
                            }
                        }
                        // Whichever finishes first (normally the shell exiting) ends the session.
                        _ = try await group.next()
                        group.cancelAll()
                    }
                }
            } catch is CancellationError {
                exitMessage = "Session closed."
            } catch let failed as SSHClient.CommandFailed {
                exitMessage = "Shell exited with status \(failed.exitCode)."
            } catch {
                exitMessage = ErrorDescription.describe(error)
            }
            await MainActor.run {
                guard let self else { return }
                self.isRunning = false
                self.statusMessage = exitMessage
                self.task = nil
                self.terminalView.feed(text: "\r\n\u{1B}[2m[\(exitMessage)]\u{1B}[0m\r\n")
            }
        }

        // Send the current size after the first layout pass.
        DispatchQueue.main.async { [bridge, view] in
            let t = view.getTerminal()
            bridge.yield(.resize(cols: t.cols, rows: t.rows))
        }
    }

    func close() {
        task?.cancel()
        task = nil
        bridge.finish()
        isRunning = false
    }

    /// The transport went away underneath us.
    func markDisconnected() {
        guard isRunning else { return }
        task?.cancel()
        task = nil
        isRunning = false
        statusMessage = "Disconnected."
        terminalView.feed(text: "\r\n\u{1B}[2m[Connection lost]\u{1B}[0m\r\n")
    }

    /// Send text as if typed (used by the "Paste" fallback and snippets).
    func send(text: String) {
        bridge.yield(.input(Array(text.utf8)))
    }
}

/// SwiftTerm delegate. Kept separate from the @MainActor session so the protocol
/// conformance has no actor isolation; SwiftTerm calls it on the main thread.
final class TerminalDelegateBridge: NSObject, TerminalViewDelegate, @unchecked Sendable {
    enum Event {
        case input([UInt8])
        case resize(cols: Int, rows: Int)
    }

    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    var onTitle: (@MainActor (String) -> Void)?

    override init() {
        (events, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        super.init()
    }

    func yield(_ event: Event) {
        continuation.yield(event)
    }

    func finish() {
        continuation.finish()
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        continuation.yield(.resize(cols: newCols, rows: newRows))
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        MainActor.assumeIsolated {
            onTitle?(title)
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        continuation.yield(.input(Array(data)))
    }

    func scrolled(source: TerminalView, position: Double) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    /// OSC 52 copy from a remote program (e.g. tmux, vim).
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let string = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            NSWorkspace.shared.open(url)
        }
    }
}
