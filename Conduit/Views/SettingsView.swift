import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            TerminalSettingsView()
                .tabItem { Label("Terminal", systemImage: "terminal") }
            KeyManagerView()
                .tabItem { Label("Keys", systemImage: "key") }
            KnownHostsView()
                .tabItem { Label("Known Hosts", systemImage: "checkmark.shield") }
        }
        .frame(width: 640, height: 440)
    }
}

private struct TerminalSettingsView: View {
    @AppStorage(TerminalPreferences.Keys.fontName) private var fontName = ""
    @AppStorage(TerminalPreferences.Keys.fontSize) private var fontSize = 13.0
    @AppStorage(TerminalPreferences.Keys.theme) private var theme = TerminalPreferences.Theme.dark.rawValue
    @AppStorage(TerminalPreferences.Keys.optionAsMeta) private var optionAsMeta = true

    private let fonts = TerminalPreferences.monospacedFontNames

    var body: some View {
        Form {
            Picker("Font", selection: $fontName) {
                Text("System Monospaced").tag("")
                Divider()
                ForEach(fonts, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            Stepper(value: $fontSize, in: 8...32, step: 1) {
                Text("Size: \(Int(fontSize)) pt")
            }
            Picker("Theme", selection: $theme) {
                ForEach(TerminalPreferences.Theme.allCases) { theme in
                    Text(theme.label).tag(theme.rawValue)
                }
            }
            Toggle("Use Option as Meta key", isOn: $optionAsMeta)
            Text("Changes apply to new terminal tabs.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

private struct KnownHostsView: View {
    @State private var entries = KnownHostsStore.shared.all
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Servers whose host keys you trusted. Remove an entry to be asked again on the next connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding()
            Table(entries, selection: $selection) {
                TableColumn("Host") { item in
                    Text(item.id).font(.callout.monospaced())
                }
                TableColumn("Key") { item in
                    Text(PrivateKeyParser.fingerprint(ofOpenSSHPublicKey: item.entry.hostKey) ?? item.entry.hostKey)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                TableColumn("Added") { item in
                    Text(item.entry.addedAt, format: .dateTime.year().month().day())
                }
                .width(90)
            }
            HStack {
                Button("Remove") {
                    if let selection {
                        KnownHostsStore.shared.forget(id: selection)
                        reload()
                    }
                }
                .disabled(selection == nil)
                Spacer()
                Button("Reload", action: reload)
            }
            .padding()
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        entries = KnownHostsStore.shared.all
        selection = nil
    }
}
