import SwiftUI

@main
struct ConduitSSHApp: App {
    @NSApplicationDelegateAdaptor(ConduitSSHAppDelegate.self) private var appDelegate
    @StateObject private var store = ConnectionStore()
    @StateObject private var sessions = SessionManager()
    @StateObject private var transfers = TransferQueue.shared

    var body: some Scene {
        Window("Conduit SSH", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(sessions)
                .environmentObject(transfers)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            AppCommands()
        }

        Window("Transfers", id: "transfers") {
            TransfersWindowView(queue: transfers)
        }
        .defaultSize(width: 720, height: 460)

        Settings {
            SettingsView()
                .environmentObject(store)
        }
    }
}

extension Notification.Name {
    static let newConnectionRequested = Notification.Name("ConduitSSHNewConnectionRequested")
}

struct AppCommands: Commands {
    @FocusedObject private var session: SSHSession?
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Connection…") {
                NotificationCenter.default.post(name: .newConnectionRequested, object: nil)
            }
            .keyboardShortcut("n", modifiers: [.command])

            Button("New Terminal Tab") {
                session?.openTerminal()
            }
            .keyboardShortcut("t", modifiers: [.command])
            .disabled(session?.state != .connected)
        }

        CommandGroup(before: .windowList) {
            Button("Transfers") {
                openWindow(id: "transfers")
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
            Divider()
        }

        CommandMenu("Connection") {
            Button("Connect") {
                if let session { Task { await session.connect() } }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(session == nil || session?.state.isActive == true)

            Button("Disconnect") {
                if let session { Task { await session.disconnect() } }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(session?.state.isActive != true)

            Divider()

            Button("Close Terminal Tab") {
                if let session,
                   let terminal = session.terminals.first(where: { $0.id == session.selectedTerminalID }) {
                    session.closeTerminal(terminal)
                }
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(session?.selectedTerminalID == nil)
        }
    }
}
