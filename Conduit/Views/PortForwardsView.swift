import SwiftUI

struct PortForwardsView: View {
    @ObservedObject var manager: PortForwardManager
    @ObservedObject var session: SSHSession
    let onEdit: () -> Void

    @EnvironmentObject private var store: ConnectionStore
    @EnvironmentObject private var sessions: SessionManager
    @State private var editing: PortForward?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Port Forwards").font(.headline)
                    Text("Forwards are saved with the connection. Toggle them while connected.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    editing = PortForward()
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
            .padding()

            Divider()

            if manager.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No port forwards")
                        .foregroundStyle(.secondary)
                    Button("Add Port Forward…") { editing = PortForward() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(manager.items) { item in
                        ForwardRow(item: item) {
                            manager.toggle(id: item.id)
                        } onEdit: {
                            editing = item.rule
                        } onDelete: {
                            manager.stop(id: item.id)
                            var connection = session.connection
                            connection.forwards.removeAll { $0.id == item.id }
                            persist(connection)
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(item: $editing) { forward in
            PortForwardEditorView(forward: forward) { updated in
                var connection = session.connection
                if let index = connection.forwards.firstIndex(where: { $0.id == updated.id }) {
                    connection.forwards[index] = updated
                } else {
                    connection.forwards.append(updated)
                }
                persist(connection)
            }
        }
    }

    private func persist(_ connection: SSHConnection) {
        try? store.save(connection, password: nil)
        sessions.connectionDidChange(connection)
    }
}

private struct ForwardRow: View {
    let item: PortForwardManager.Item
    let onToggle: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.rule.label.isEmpty ? item.rule.kind.label : item.rule.label)
                        .fontWeight(.medium)
                    if !item.rule.label.isEmpty {
                        Text(item.rule.kind.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.rule.summary)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if case .failed(let message) = item.status {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Spacer()
            if item.status == .running && item.rule.kind != .remote {
                Text("\(item.activeConnections) open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if item.status == .running, item.rule.kind == .local, let url = browserURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.borderless)
                .help("Open \(url.absoluteString)")
            }
            Button(item.status.isActive ? "Stop" : "Start", action: onToggle)
            Menu {
                Button("Edit…", action: onEdit)
                Button("Delete", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch item.status {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return Color.secondary.opacity(0.4)
        }
    }

    private var browserURL: URL? {
        let host = item.rule.bindHost == "0.0.0.0" ? "127.0.0.1" : item.rule.bindHost
        return URL(string: "http://\(host):\(item.rule.bindPort)")
    }
}
