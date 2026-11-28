import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: ConnectionStore
    @EnvironmentObject private var sessions: SessionManager
    @EnvironmentObject private var transfers: TransferQueue

    @State private var selection: UUID?
    @State private var editorTarget: EditorTarget?
    @State private var connectionToDelete: SSHConnection?

    var body: some View {
        NavigationSplitView {
            SidebarView(
                selection: $selection,
                onNew: { editorTarget = .new },
                onEdit: { editorTarget = .edit($0) },
                onDelete: { connectionToDelete = $0 },
                onConnect: connect
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 400)
        } detail: {
            if let id = selection, let connection = store.connection(id: id) {
                SessionContainerView(
                    session: sessions.session(for: connection, store: store),
                    onEdit: { editorTarget = .edit(connection) }
                )
                .id(id)
            } else {
                WelcomeView(onNew: { editorTarget = .new })
            }
        }
        .sheet(item: $editorTarget) { target in
            ConnectionEditorView(original: target.connection) { saved in
                selection = saved.id
                sessions.connectionDidChange(saved)
            }
        }
        .confirmationDialog(
            "Delete \(connectionToDelete?.displayName ?? "connection")?",
            isPresented: Binding(get: { connectionToDelete != nil }, set: { if !$0 { connectionToDelete = nil } }),
            presenting: connectionToDelete
        ) { connection in
            Button("Delete", role: .destructive) {
                if selection == connection.id { selection = nil }
                Task { await sessions.remove(connection.id) }
                store.delete(connection)
            }
        } message: { _ in
            Text("The saved password is also removed from the Keychain. This cannot be undone.")
        }
        // "File already exists" questions from any transfer are asked here.
        .sheet(item: Binding(get: { transfers.activeConflict }, set: { _ in })) { request in
            ConflictPromptView(request: request) { action, applyToAll in
                transfers.answer(request, action: action, applyToAll: applyToAll)
            }
        }
        .onAppear {
            // Lets transfers restored from the last run find their connection.
            transfers.attach(sessions: sessions, store: store)
        }
        .onReceive(NotificationCenter.default.publisher(for: .newConnectionRequested)) { _ in
            editorTarget = .new
        }
    }

    private func connect(_ connection: SSHConnection) {
        selection = connection.id
        let session = sessions.session(for: connection, store: store)
        Task { await session.connect() }
    }
}

enum EditorTarget: Identifiable {
    case new
    case edit(SSHConnection)

    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let connection): return connection.id.uuidString
        }
    }

    var connection: SSHConnection? {
        if case .edit(let connection) = self { return connection }
        return nil
    }
}

struct WelcomeView: View {
    let onNew: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.secondary)
            Text("Select a connection")
                .font(.title2)
            Text("Pick a saved host in the sidebar, or add a new one.")
                .foregroundStyle(.secondary)
            Button("New Connection…", action: onNew)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
