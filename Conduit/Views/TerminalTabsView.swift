import SwiftUI
import SwiftTerm

/// A tab strip of shells on the same connection, with the selected terminal below.
struct TerminalTabsView: View {
    @ObservedObject var session: SSHSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(session.terminals) { terminal in
                            TerminalTabButton(
                                terminal: terminal,
                                isSelected: terminal.id == session.selectedTerminalID,
                                onSelect: { session.selectedTerminalID = terminal.id },
                                onClose: { session.closeTerminal(terminal) }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                }
                Button {
                    session.openTerminal()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(session.state != .connected)
                .help("New terminal tab (⌘T)")
                .padding(.horizontal, 10)
            }
            .frame(height: 30)
            .background(.bar)

            Divider()

            if let terminal = session.terminals.first(where: { $0.id == session.selectedTerminalID }) {
                TerminalHostView(terminal: terminal)
                    .id(terminal.id)
            } else {
                VStack(spacing: 10) {
                    Text("No terminal open").foregroundStyle(.secondary)
                    Button("Open Terminal") { session.openTerminal() }
                        .disabled(session.state != .connected)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct TerminalTabButton: View {
    @ObservedObject var terminal: TerminalSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(terminal.isRunning ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(terminal.title)
                .lineLimit(1)
                .frame(maxWidth: 180)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.borderless)
            .opacity(hovering || isSelected ? 1 : 0)
            .help("Close tab")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
    }
}

/// Embeds the session-owned SwiftTerm view. A container view is used so the same
/// TerminalView can be re-parented when SwiftUI rebuilds this representable.
struct TerminalHostView: NSViewRepresentable {
    let terminal: TerminalSession

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if terminal.terminalView.superview !== container {
            attach(to: container)
        }
    }

    private func attach(to container: NSView) {
        let view = terminal.terminalView
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
        }
    }
}
