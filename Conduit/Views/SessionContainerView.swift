import SwiftUI

/// The detail pane for one connection: terminals, file browser and port forwards.
struct SessionContainerView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case terminal = "Terminal"
        case files = "Files"
        case tunnels = "Port Forwards"

        var id: String { rawValue }

        var systemImage: String {
            switch self {
            case .terminal: return "terminal"
            case .files: return "folder"
            case .tunnels: return "arrow.left.arrow.right"
            }
        }
    }

    @ObservedObject var session: SSHSession
    let onEdit: () -> Void

    @State private var tab: Tab = .terminal
    @EnvironmentObject private var transfers: TransferQueue
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            switch session.state {
            case .connected:
                connectedBody
            case .connecting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text(session.connectingHop.map { "Connecting to \($0)…" } ?? "Connecting to \(session.connection.endpoint)…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .idle, .disconnected, .failed:
                if !session.terminals.isEmpty && tab == .terminal {
                    // Keep the old scrollback visible after a drop.
                    VStack(spacing: 0) {
                        DisconnectedBanner(session: session)
                        TerminalTabsView(session: session)
                    }
                } else {
                    DisconnectedView(session: session, onEdit: onEdit)
                }
            }
        }
        .navigationTitle(session.connection.displayName)
        .navigationSubtitle(session.statusText)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases) { tab in
                        Label(tab.rawValue, systemImage: tab.systemImage).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(session.state != .connected)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if session.state.isActive {
                    Button {
                        Task { await session.disconnect() }
                    } label: {
                        Label("Disconnect", systemImage: "bolt.slash")
                    }
                    .help("Disconnect")
                } else {
                    Button {
                        Task { await session.connect() }
                    } label: {
                        Label("Connect", systemImage: "bolt.fill")
                    }
                    .help("Connect")
                }
                Button {
                    openWindow(id: "transfers")
                } label: {
                    Label("Transfers", systemImage: "arrow.up.arrow.down")
                        .overlay(alignment: .topTrailing) {
                            TransferBadge(active: transfers.activeCount, failed: transfers.failedCount)
                                .offset(x: 8, y: -6)
                        }
                }
                .help("Transfers (⌥⌘T)")
                Button(action: onEdit) {
                    Label("Edit Connection", systemImage: "slider.horizontal.3")
                }
                .help("Edit connection")
            }
        }
        .focusedSceneObject(session)
        .sheet(item: $session.hostKeyChallenge) { challenge in
            HostKeyPromptView(challenge: challenge) { trust in
                session.answerHostKeyChallenge(trust: trust)
            }
        }
        .sheet(item: $session.passwordRequest) { request in
            PasswordPromptView(prompt: request.prompt) { password, save in
                session.answerPasswordRequest(password: password, save: save)
            }
        }
    }

    @ViewBuilder
    private var connectedBody: some View {
        switch tab {
        case .terminal:
            TerminalTabsView(session: session)
        case .files:
            FileBrowserView(model: session.fileBrowser, transfers: TransferQueue.shared, connectionID: session.id)
        case .tunnels:
            PortForwardsView(manager: session.forwards, session: session, onEdit: onEdit)
        }
    }
}

/// Count shown on the toolbar's Transfers button: active transfers, or red when some failed.
private struct TransferBadge: View {
    let active: Int
    let failed: Int

    var body: some View {
        if active > 0 || failed > 0 {
            Text(active > 0 ? "\(active)" : "!")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 14, minHeight: 14)
                .background(Capsule().fill(active > 0 ? Color.accentColor : Color.red))
                .allowsHitTesting(false)
        }
    }
}

private struct DisconnectedBanner: View {
    @ObservedObject var session: SSHSession

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(session.statusText)
            Spacer()
            Button("Reconnect") {
                Task { await session.connect() }
            }
        }
        .padding(8)
        .background(.bar)
    }
}

private struct DisconnectedView: View {
    @ObservedObject var session: SSHSession
    let onEdit: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(iconColor)
            Text(session.connection.displayName)
                .font(.title2)
            Text("\(session.connection.username)@\(session.connection.endpoint)")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if case .failed(let message) = session.state {
                Text(message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Edit…", action: onEdit)
                Button("Connect") {
                    Task { await session.connect() }
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var icon: String {
        if case .failed = session.state { return "exclamationmark.triangle" }
        return "server.rack"
    }

    private var iconColor: Color {
        if case .failed = session.state { return .orange }
        return .secondary
    }
}

struct HostKeyPromptView: View {
    let challenge: HostKeyChallenge
    let onAnswer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch challenge.kind {
            case .unknown:
                Label("Unknown host", systemImage: "questionmark.circle")
                    .font(.title2)
                Text("This is the first connection to **\(challenge.host):\(String(challenge.port))**. Check that the fingerprint matches the server's before trusting it.")
            case .changed(let previous):
                Label("Host key has changed", systemImage: "exclamationmark.octagon.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                Text("The key presented by **\(challenge.host):\(String(challenge.port))** is different from the one saved earlier. This happens when a server is reinstalled, but it can also mean someone is intercepting the connection. Do not continue unless you know why it changed.")
                LabeledContent("Saved key") {
                    Text(previous).font(.callout.monospaced()).textSelection(.enabled)
                }
            }
            LabeledContent("Key type") {
                Text(challenge.keyType).font(.callout.monospaced())
            }
            LabeledContent("Fingerprint") {
                Text(challenge.fingerprint).font(.callout.monospaced()).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onAnswer(false) }
                    .keyboardShortcut(.cancelAction)
                Button(isChanged ? "Replace Key and Connect" : "Trust and Connect") { onAnswer(true) }
                    .keyboardShortcut(isChanged ? nil : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }

    private var isChanged: Bool {
        if case .changed = challenge.kind { return true }
        return false
    }
}

struct PasswordPromptView: View {
    let prompt: String
    let onAnswer: (String?, Bool) -> Void

    @State private var password = ""
    @State private var save = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt).font(.headline)
            SecureField("Password", text: $password)
                .textContentType(.password)
                .onSubmit { onAnswer(password, save) }
            Toggle("Save password in Keychain", isOn: $save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onAnswer(nil, false) }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { onAnswer(password, save) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .interactiveDismissDisabled()
    }
}
