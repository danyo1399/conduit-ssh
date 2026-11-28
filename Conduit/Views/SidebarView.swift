import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var store: ConnectionStore
    @EnvironmentObject private var sessions: SessionManager

    @Binding var selection: UUID?
    let onNew: () -> Void
    let onEdit: (SSHConnection) -> Void
    let onDelete: (SSHConnection) -> Void
    let onConnect: (SSHConnection) -> Void

    @State private var search = ""

    var body: some View {
        List(selection: $selection) {
            ForEach(store.groups, id: \.self) { group in
                let items = filtered(store.connections(in: group))
                if !items.isEmpty {
                    Section(group.isEmpty ? "Connections" : group) {
                        ForEach(items) { connection in
                            ConnectionRow(
                                connection: connection,
                                session: sessions.existingSession(for: connection.id),
                                via: store.jumpDescription(for: connection)
                            )
                                .tag(connection.id)
                                .contextMenu { menu(for: connection) }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $search, placement: .sidebar, prompt: "Filter")
        .overlay {
            if store.connections.isEmpty {
                VStack(spacing: 8) {
                    Text("No connections").foregroundStyle(.secondary)
                    Button("Add Connection", action: onNew)
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button(action: onNew) {
                    Label("New Connection", systemImage: "plus")
                }
                .help("New connection (⌘N)")
            }
        }
    }

    private func filtered(_ connections: [SSHConnection]) -> [SSHConnection] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return connections }
        return connections.filter {
            $0.displayName.localizedCaseInsensitiveContains(needle)
                || $0.host.localizedCaseInsensitiveContains(needle)
                || $0.username.localizedCaseInsensitiveContains(needle)
        }
    }

    @ViewBuilder
    private func menu(for connection: SSHConnection) -> some View {
        Button("Connect") { onConnect(connection) }
        if let session = sessions.existingSession(for: connection.id), session.state.isActive {
            Button("Disconnect") { Task { await session.disconnect() } }
        }
        Divider()
        Button("Edit…") { onEdit(connection) }
        Button("Duplicate") { store.duplicate(connection) }
        Button("Copy ssh Command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(store.sshCommand(for: connection), forType: .string)
        }
        Divider()
        Button("Delete…", role: .destructive) { onDelete(connection) }
    }
}

private struct ConnectionRow: View {
    let connection: SSHConnection
    let session: SSHSession?
    let via: String?

    var body: some View {
        HStack(spacing: 8) {
            if let session {
                SessionStatusDot(session: session)
            } else {
                Circle().fill(.quaternary).frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(connection.displayName)
                    .lineLimit(1)
                Text("\(connection.username)@\(connection.endpoint)" + (via.map { " via \($0)" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(via.map { "Through \($0)" } ?? "")
            }
        }
        .padding(.vertical, 2)
    }
}

struct SessionStatusDot: View {
    @ObservedObject var session: SSHSession

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(session.statusText)
    }

    private var color: Color {
        switch session.state {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .idle, .disconnected: return Color.secondary.opacity(0.4)
        }
    }
}
