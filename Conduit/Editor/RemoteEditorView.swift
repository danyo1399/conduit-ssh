import AppKit
import SwiftUI

/// Contents of a remote file editor window: a bar with Save, the text, and a status line.
struct RemoteEditorView: View {
    @ObservedObject var model: RemoteEditorModel
    @AppStorage("editor.wrapLines") private var wrapLines = true
    @AppStorage("editor.fontSize") private var fontSize = 12.0

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            content
            if let message = model.saveError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(message).lineLimit(2).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { model.saveError = nil }
                }
                .padding(8)
                .background(.bar)
            }
            Divider()
            statusBar
        }
        .alert(
            "\"\(model.name)\" changed on the server",
            isPresented: $model.remoteChangeDetected
        ) {
            Button("Overwrite", role: .destructive) {
                Task { await model.save(overwritingRemoteChanges: true) }
            }
            Button("Reload from Server") {
                Task { await model.load() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Someone changed, moved or deleted this file since you opened it. Overwrite it with your version, or reload it and lose your changes?")
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await model.save() }
            } label: {
                Label("Save", systemImage: "square.and.arrow.up")
            }
            .disabled(model.phase != .ready || model.isSaving)
            .help("Upload your changes to the server (⌘S)")

            Button {
                Task { await model.load() }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .disabled(model.isSaving || model.phase == .loading || model.isDirty)
            .help(model.isDirty ? "Save or close the window to discard your changes first" : "Download the file again")

            Spacer()

            Toggle(isOn: $wrapLines) { Image(systemName: "text.word.spacing") }
                .toggleStyle(.button)
                .help("Wrap long lines")
            Stepper(value: $fontSize, in: 9...28, step: 1) {
                Image(systemName: "textformat.size")
            }
            .help("Font size")
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView("Downloading \(model.name)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.orange)
                Text("Could not open \"\(model.name)\"")
                    .font(.title3)
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 420)
                Button("Try Again") { Task { await model.load() } }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            PlainTextEditor(model: model, version: model.contentVersion, wrapLines: wrapLines, fontSize: fontSize)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Text(model.remotePath)
                .lineLimit(1)
                .truncationMode(.head)
                .textSelection(.enabled)
            Spacer()
            if model.isSaving {
                ProgressView().controlSize(.small)
                Text("Saving…")
            } else if model.isDirty {
                Text("Edited")
            } else if let saved = model.lastSaved {
                Text("Saved \(saved, format: .dateTime.hour().minute().second())")
            }
            if model.phase == .ready {
                Text("·")
                Text(model.encodingName)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

/// A plain-text NSTextView for code and config files: monospaced, with undo and the
/// find bar, and none of the smart quotes or dashes that would corrupt them.
private struct PlainTextEditor: NSViewRepresentable {
    let model: RemoteEditorModel
    /// The model's `contentVersion`; when it changes the text is replaced from the model.
    let version: Int
    let wrapLines: Bool
    let fontSize: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.string = model.text
        textView.delegate = context.coordinator
        context.coordinator.appliedVersion = version
        context.coordinator.appliedFontSize = fontSize
        applyWrapping(wrapLines, to: scrollView, textView: textView)
        context.coordinator.appliedWrap = wrapLines

        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        if coordinator.appliedVersion != version {
            // Reloaded from the server: replace the text and forget the old undo history.
            textView.string = model.text
            textView.undoManager?.removeAllActions()
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            coordinator.appliedVersion = version
        }
        if coordinator.appliedFontSize != fontSize {
            textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            coordinator.appliedFontSize = fontSize
        }
        if coordinator.appliedWrap != wrapLines {
            applyWrapping(wrapLines, to: scrollView, textView: textView)
            coordinator.appliedWrap = wrapLines
        }
    }

    private func applyWrapping(_ wrap: Bool, to scrollView: NSScrollView, textView: NSTextView) {
        guard let container = textView.textContainer else { return }
        let huge = CGFloat.greatestFiniteMagnitude
        scrollView.hasHorizontalScroller = !wrap
        textView.isHorizontallyResizable = !wrap
        textView.maxSize = NSSize(width: huge, height: huge)
        container.widthTracksTextView = wrap
        if wrap {
            container.containerSize = NSSize(width: scrollView.contentSize.width, height: huge)
            textView.frame.size.width = scrollView.contentSize.width
        } else {
            container.containerSize = NSSize(width: huge, height: huge)
        }
        textView.autoresizingMask = wrap ? [.width] : [.width, .height]
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: RemoteEditorModel
        var appliedVersion = -1
        var appliedFontSize = 0.0
        var appliedWrap = true

        init(model: RemoteEditorModel) {
            self.model = model
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            model.textDidChange(textView.string)
        }
    }
}
