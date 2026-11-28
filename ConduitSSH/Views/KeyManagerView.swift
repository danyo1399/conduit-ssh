import SwiftUI
import UniformTypeIdentifiers

/// Lists SSH keys stored in the Keychain; import, generate, copy public key, delete.
struct KeyManagerView: View {
    @EnvironmentObject private var store: ConnectionStore
    /// When set, a "Use" button appears so the editor can pick a key.
    var onSelect: ((SSHKeyItem) -> Void)?

    @State private var selection: SSHKeyItem.ID?
    @State private var showingImport = false
    @State private var showingGenerate = false
    @State private var keyToDelete: SSHKeyItem?
    @State private var copiedKeyID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SSH Keys").font(.headline)
                    Text("Private keys and passphrases are stored in your login Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Generate…") { showingGenerate = true }
                Button("Import…") { showingImport = true }
            }
            .padding()

            Divider()

            if store.keys.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "key")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No keys yet").foregroundStyle(.secondary)
                    Text("Import an existing private key, or generate a new Ed25519 key.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(store.keys, selection: $selection) { key in
                    KeyRow(
                        key: key,
                        usedBy: store.connections(using: key).count,
                        copied: copiedKeyID == key.id,
                        onCopy: { copyPublicKey(key) },
                        onSelect: onSelect.map { select in { select(key) } },
                        onDelete: { keyToDelete = key }
                    )
                    .tag(key.id)
                }
                .listStyle(.inset)
            }
        }
        .sheet(isPresented: $showingImport) {
            ImportKeyView()
        }
        .sheet(isPresented: $showingGenerate) {
            GenerateKeyView()
        }
        .confirmationDialog(
            "Delete \"\(keyToDelete?.name ?? "key")\"?",
            isPresented: Binding(get: { keyToDelete != nil }, set: { if !$0 { keyToDelete = nil } }),
            presenting: keyToDelete
        ) { key in
            Button("Delete Key", role: .destructive) { store.deleteKey(key) }
        } message: { key in
            let count = store.connections(using: key).count
            Text(count > 0
                 ? "The key is removed from the Keychain. \(count) connection(s) use it and will need a new key."
                 : "The key is removed from the Keychain. This cannot be undone.")
        }
    }

    private func copyPublicKey(_ key: SSHKeyItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key.publicKey, forType: .string)
        copiedKeyID = key.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedKeyID == key.id { copiedKeyID = nil }
        }
    }
}

private struct KeyRow: View {
    let key: SSHKeyItem
    let usedBy: Int
    let copied: Bool
    let onCopy: () -> Void
    let onSelect: (() -> Void)?
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key.fill")
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(key.name).fontWeight(.medium)
                    Text(key.algorithm)
                        .font(.caption)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                    if key.hasPassphrase {
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Encrypted with a passphrase (also stored in the Keychain)")
                    }
                }
                Text(key.fingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if usedBy > 0 {
                    Text("Used by \(usedBy) connection\(usedBy == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(copied ? "Copied" : "Copy Public Key", action: onCopy)
                .help("Copy the line to add to ~/.ssh/authorized_keys on a server")
            if let onSelect {
                Button("Use", action: onSelect)
            }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }
}

private struct ImportKeyView: View {
    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var keyText = ""
    @State private var passphrase = ""
    @State private var errorMessage: String?
    @State private var showingFileImporter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Private Key").font(.headline)
            Text("Paste a private key or choose the key file (for example ~/.ssh/id_ed25519). Ed25519 and RSA keys in OpenSSH format and ECDSA keys in PEM format are supported.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("Name", text: $name, prompt: Text("e.g. Work laptop"))
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $keyText)
                .font(.caption.monospaced())
                .frame(height: 170)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                .overlay(alignment: .topLeading) {
                    if keyText.isEmpty {
                        Text("-----BEGIN OPENSSH PRIVATE KEY-----")
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                            .padding(6)
                            .allowsHitTesting(false)
                    }
                }

            HStack {
                Button("Choose File…") { showingFileImporter = true }
                Text("Hidden folders: press ⇧⌘. in the file dialog.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SecureField("Passphrase (if the key is encrypted)", text: $passphrase)
                .textFieldStyle(.roundedBorder)

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Import", action: importKey)
                    .keyboardShortcut(.defaultAction)
                    .disabled(keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.data, .text], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                keyText = try String(contentsOf: url, encoding: .utf8)
                if name.isEmpty { name = url.lastPathComponent }
                errorMessage = nil
            } catch {
                errorMessage = "Could not read the file: \(error.localizedDescription)"
            }
        }
    }

    private func importKey() {
        do {
            try store.importKey(name: name, privateKeyText: keyText, passphrase: passphrase)
            dismiss()
        } catch {
            errorMessage = ErrorDescription.describe(error)
        }
    }
}

private struct GenerateKeyView: View {
    @EnvironmentObject private var store: ConnectionStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var generated: SSHKeyItem?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Generate Ed25519 Key").font(.headline)
            if let generated {
                Text("Key created and saved in the Keychain. Add this public key to ~/.ssh/authorized_keys on each server:")
                    .fixedSize(horizontal: false, vertical: true)
                Text(generated.publicKey)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                HStack {
                    Button("Copy Public Key") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(generated.publicKey, forType: .string)
                    }
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                TextField("Name / comment", text: $name, prompt: Text("e.g. conduit-ssh@macbook"))
                    .textFieldStyle(.roundedBorder)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).font(.callout)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Generate") {
                        do {
                            generated = try store.generateEd25519Key(name: name)
                        } catch {
                            errorMessage = ErrorDescription.describe(error)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
