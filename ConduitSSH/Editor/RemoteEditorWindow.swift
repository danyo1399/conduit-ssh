import AppKit
import SwiftUI

/// Opens remote files in editor windows, one window per file. The windows are
/// AppKit windows hosting SwiftUI so closing one with unsaved changes can be stopped.
@MainActor
final class RemoteEditorController: NSObject, NSWindowDelegate {
    private static var openEditors: [String: RemoteEditorController] = [:]

    let model: RemoteEditorModel
    private let key: String
    private let window: EditorWindow

    /// Opens `file` in an editor, or brings its window forward if it is already open.
    static func open(_ file: RemoteFile, session: SSHSession) {
        let key = "\(session.id.uuidString):\(file.path)"
        if let existing = openEditors[key] {
            existing.bringToFront()
            return
        }
        let controller = RemoteEditorController(model: RemoteEditorModel(file: file, session: session), key: key)
        openEditors[key] = controller
        controller.show()
        Task { await controller.model.load() }
    }

    /// Editors with changes that have not been saved to the server.
    static var unsavedEditors: [RemoteEditorController] {
        openEditors.values.filter { $0.model.isDirty }
    }

    func bringToFront() {
        window.makeKeyAndOrderFront(nil)
    }

    private init(model: RemoteEditorModel, key: String) {
        self.model = model
        self.key = key
        window = EditorWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        let hosting = NSHostingController(rootView: RemoteEditorView(model: model))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 820, height: 620))
        window.contentMinSize = NSSize(width: 420, height: 260)
        window.title = model.name
        window.subtitle = "\(model.connectionName) — \(model.remotePath)"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.editor = model

        model.onDirtyChange = { [weak self] dirty in
            self?.window.isDocumentEdited = dirty
        }
    }

    private func show() {
        if let current = NSApp.keyWindow {
            // Cascade from the window the user is in, like new documents do.
            let frame = current.frame
            window.setFrameTopLeftPoint(NSPoint(x: frame.minX + 40, y: frame.maxY - 40))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save changes to \"\(model.name)\" on \(model.connectionName)?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                Task {
                    // If the save fails or finds a conflict, the window stays open
                    // and shows why.
                    if await self.model.save() { self.window.close() }
                }
            case .alertSecondButtonReturn:
                self.window.close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        model.onDirtyChange = nil
        Self.openEditors[key] = nil
    }
}

/// Handles the editor's key equivalents itself, so they work whatever the main menu holds.
private final class EditorWindow: NSWindow {
    weak var editor: RemoteEditorModel?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        guard let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }

        if key == "s", flags == .command, let editor {
            Task { await editor.save() }
            return true
        }

        var action: NSTextFinder.Action?
        if key == "f" && flags == .command { action = .showFindInterface }
        if key == "f" && flags == [.command, .option] { action = .showReplaceInterface }
        if key == "g" && flags == .command { action = .nextMatch }
        if key == "g" && flags == [.command, .shift] { action = .previousMatch }
        if let action, let textView = contentView.flatMap({ Self.editorTextView(in: $0) }) {
            let item = NSMenuItem()
            item.tag = action.rawValue
            textView.performTextFinderAction(item)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The editor's text view (not the find bar's field editor, which is also an NSTextView).
    private static func editorTextView(in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView, textView.usesFindBar { return textView }
        for subview in view.subviews {
            if let found = editorTextView(in: subview) { return found }
        }
        return nil
    }
}

/// Asks before quitting while editors have unsaved changes.
@MainActor
final class ConduitSSHAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let unsaved = RemoteEditorController.unsavedEditors
        guard !unsaved.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = unsaved.count == 1
            ? "\"\(unsaved[0].model.name)\" has unsaved changes."
            : "\(unsaved.count) files have unsaved changes."
        alert.informativeText = "If you quit now, the changes will not be uploaded to the server."
        alert.addButton(withTitle: "Review Changes")
        alert.addButton(withTitle: "Quit Anyway")
        if alert.runModal() == .alertSecondButtonReturn {
            return .terminateNow
        }
        unsaved.first?.bringToFront()
        return .terminateCancel
    }
}
