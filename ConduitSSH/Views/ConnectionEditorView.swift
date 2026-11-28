import SwiftUI

struct ConnectionEditorView: View {
    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    let original: SSHConnection?
    let onSave: (SSHConnection) -> Void

    @State private var draft: SSHConnection
    @State private var password = ""
    @State private var passwordEdited = false
    @State private var hasSavedPassword = false
    @State private var showingKeyManager = false
    @State private var editingForward: PortForward?
    @State private var errorMessage: String?

    init(original: SSHConnection?, onSave: @escaping (SSHConnection) -> Void) {
        self.original = original
        self.onSave = onSave
        _draft = State(initialValue: original ?? SSHConnection())
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Server") {
                    TextField("Name", text: $draft.name, prompt: Text("Optional, e.g. Production web"))
                    TextField("Host", text: $draft.host, prompt: Text("example.com or 10.0.0.5"))
                    TextField("Port", value: $draft.port, format: .number.grouping(.never))
                    TextField("Group", text: $draft.group, prompt: Text("Optional folder in the sidebar"))
                }

                Section("Authentication") {
                    TextField("Username", text: $draft.username)
                        .textContentType(.username)
                    Picker("Method", selection: $draft.authMethod) {
                        ForEach(AuthMethod.allCases) { method in
                            Text(method.label).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch draft.authMethod {
                    case .password:
                        SecureField(
                            "Password",
                            text: Binding(get: { password }, set: { password = $0; passwordEdited = true }),
                            prompt: Text(hasSavedPassword ? "Saved in Keychain" : "Leave empty to ask each time")
                        )
                        if hasSavedPassword {
                            Button("Remove Saved Password") {
                                password = ""
                                passwordEdited = true
                                hasSavedPassword = false
                            }
                            .buttonStyle(.link)
                        }
                    case .privateKey:
                        HStack {
                            Picker("Key", selection: $draft.keyID) {
                                Text("Choose a key…").tag(UUID?.none)
                                ForEach(store.keys) { key in
                                    Text("\(key.name) (\(key.algorithm))").tag(UUID?.some(key.id))
                                }
                            }
                            Button("Manage Keys…") { showingKeyManager = true }
                        }
                        if let key = store.key(id: draft.keyID) {
                            Text(key.fingerprint)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section {
                    Picker("Jump host", selection: $draft.jumpHostID) {
                        Text("None (connect directly)").tag(UUID?.none)
                        let candidates = store.possibleJumpHosts(for: draft)
                        if !candidates.isEmpty { Divider() }
                        ForEach(candidates) { host in
                            Text("\(host.displayName) (\(host.username)@\(host.endpoint))").tag(UUID?.some(host.id))
                        }
                    }
                    if let route = store.jumpDescription(for: draft) {
                        Text("Route: this Mac → \(route) → \(draft.host.isEmpty ? "this host" : draft.host)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Proxy Jump")
                } footer: {
                    Text("Like ssh -J. The connection is tunnelled through another saved connection, which uses its own login. Host names are resolved by the jump host, so private addresses work.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if draft.forwards.isEmpty {
                        Text("No port forwards")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(draft.forwards) { forward in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(forward.label.isEmpty ? forward.kind.label : forward.label)
                                Text(forward.summary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if forward.autoStart {
                                Text("Auto").font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Edit") { editingForward = forward }
                            Button(role: .destructive) {
                                draft.forwards.removeAll { $0.id == forward.id }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button("Add Port Forward…") { editingForward = PortForward() }
                } header: {
                    Text("Port Forwarding")
                }

                Section("Advanced") {
                    TextField("Initial remote folder", text: $draft.initialRemotePath, prompt: Text("Home folder"))
                    TextField("Terminal type (TERM)", text: $draft.terminalType)
                    TextField("Notes", text: $draft.notes, axis: .vertical)
                        .lineLimit(2...5)
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .padding(.horizontal)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isValid)
            }
            .padding()
        }
        .frame(width: 520, height: 640)
        .onAppear {
            if let original {
                hasSavedPassword = store.password(for: original)?.isEmpty == false
            }
        }
        .sheet(isPresented: $showingKeyManager) {
            VStack(spacing: 0) {
                KeyManagerView(onSelect: { key in
                    draft.keyID = key.id
                    showingKeyManager = false
                })
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { showingKeyManager = false }
                        .keyboardShortcut(.defaultAction)
                }
                .padding()
            }
            .frame(width: 620, height: 460)
        }
        .sheet(item: $editingForward) { forward in
            PortForwardEditorView(forward: forward) { updated in
                if let index = draft.forwards.firstIndex(where: { $0.id == updated.id }) {
                    draft.forwards[index] = updated
                } else {
                    draft.forwards.append(updated)
                }
            }
        }
    }

    private func save() {
        draft.host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only touch the Keychain when the password field was edited.
        let newPassword: String? = (draft.authMethod == .password && passwordEdited) ? password : nil
        do {
            try store.save(draft, password: newPassword)
            onSave(draft)
            dismiss()
        } catch {
            errorMessage = ErrorDescription.describe(error)
        }
    }
}

struct PortForwardEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PortForward
    let onSave: (PortForward) -> Void

    init(forward: PortForward, onSave: @escaping (PortForward) -> Void) {
        _draft = State(initialValue: forward)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Type", selection: $draft.kind) {
                    ForEach(PortForward.Kind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("Label", text: $draft.label, prompt: Text("Optional, e.g. Postgres"))

                Section(draft.kind == .remote ? "Listen on server" : "Listen on this Mac") {
                    TextField("Bind address", text: $draft.bindHost)
                    TextField("Port", value: $draft.bindPort, format: .number.grouping(.never))
                }

                if draft.kind != .dynamic {
                    Section(draft.kind == .remote ? "Connect from this Mac to" : "Connect from server to") {
                        TextField("Host", text: $draft.targetHost)
                        TextField("Port", value: $draft.targetPort, format: .number.grouping(.never))
                    }
                }

                Toggle("Start automatically when connected", isOn: $draft.autoStart)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isValid)
            }
            .padding()
        }
        .frame(width: 440, height: 460)
    }

    private var explanation: String {
        switch draft.kind {
        case .local:
            return "Like ssh -L. Connections to the port on this Mac are carried over SSH and opened from the server to the target host."
        case .remote:
            return "Like ssh -R. The server listens on the port and sends connections back over SSH to the target host, opened from this Mac."
        case .dynamic:
            return "Like ssh -D. A SOCKS5 proxy on this Mac; point a browser or app at it to send its traffic out through the server."
        }
    }
}
