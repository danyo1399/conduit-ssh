import SwiftUI
import UniformTypeIdentifiers

struct FileBrowserView: View {
    @ObservedObject var model: FileBrowserModel
    @ObservedObject var transfers: TransferQueue
    let connectionID: UUID

    @State private var selection = Set<RemoteFile.ID>()
    @State private var sortOrder: [KeyPathComparator<RemoteFile>] = [KeyPathComparator(\.name)]
    @State private var pathField = ""
    @State private var isEditingPath = false
    @State private var namePrompt: NamePrompt?
    @State private var pendingDelete: [RemoteFile] = []
    @State private var permissionsTarget: RemoteFile?
    @State private var isDropTargeted = false
    @State private var showTransfers = true

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                fileTable
                if model.isLoading && model.files.isEmpty {
                    ProgressView()
                }
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            if let message = model.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(message).lineLimit(2).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { model.errorMessage = nil }
                }
                .padding(8)
                .background(.bar)
            }
            if showTransfers && !sessionTransfers.isEmpty {
                Divider()
                TransfersListView(queue: transfers, connectionID: connectionID, compact: true)
                    .frame(height: 190)
            }
            statusBar
        }
        .task { await model.loadIfNeeded() }
        .onChange(of: model.path) { _, newValue in
            pathField = newValue
            selection.removeAll()
        }
        .sheet(item: $namePrompt) { prompt in
            NamePromptView(prompt: prompt)
        }
        .sheet(item: $permissionsTarget) { file in
            PermissionsEditorView(file: file) { mode in
                Task { await model.setPermissions(file, to: mode) }
            }
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })
        ) {
            Button("Delete", role: .destructive) {
                let targets = pendingDelete
                pendingDelete = []
                Task { await model.delete(targets) }
            }
        } message: {
            Text("Folders are deleted with everything inside them. This cannot be undone.")
        }
    }

    // MARK: Pieces

    private var toolbar: some View {
        HStack(spacing: 6) {
            Group {
                Button { Task { await model.goBack() } } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack)
                    .help("Back")
                Button { Task { await model.goForward() } } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward)
                    .help("Forward")
                Button { Task { await model.goUp() } } label: { Image(systemName: "arrow.up") }
                    .disabled(model.path == "/" || model.path.isEmpty)
                    .help("Enclosing folder")
            }
            .buttonStyle(.borderless)

            if isEditingPath {
                TextField("Path", text: $pathField)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit {
                        isEditingPath = false
                        let target = pathField.trimmingCharacters(in: .whitespaces)
                        if !target.isEmpty { Task { await model.navigate(to: target) } }
                    }
                    .onExitCommand { isEditingPath = false; pathField = model.path }
            } else {
                breadcrumbs
                    .onTapGesture(count: 2) { isEditingPath = true }
            }

            Spacer(minLength: 8)

            TextField("Filter", text: $model.filterText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 150)

            Group {
                Toggle(isOn: $model.showHidden) { Image(systemName: "eye") }
                    .toggleStyle(.button)
                    .help("Show hidden files")
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh")
                Button { namePrompt = .newFolder(model) } label: { Image(systemName: "folder.badge.plus") }
                    .help("New folder")
                Button(action: chooseUpload) { Image(systemName: "square.and.arrow.up") }
                    .help("Upload files…")
                Button { download(selectedFiles) } label: { Image(systemName: "square.and.arrow.down") }
                    .disabled(selectedFiles.isEmpty)
                    .help("Download selected…")
                Button { pendingDelete = selectedFiles } label: { Image(systemName: "trash") }
                    .disabled(selectedFiles.isEmpty)
                    .help("Delete selected")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(RemotePath.breadcrumbs(for: model.path).enumerated()), id: \.offset) { index, crumb in
                    if index > 1 {
                        Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                    }
                    Button(crumb.name) {
                        Task { await model.navigate(to: crumb.path) }
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                }
            }
        }
        .help("Double-click to type a path")
    }

    private var fileTable: some View {
        Table(sortedFiles, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { file in
                HStack(spacing: 6) {
                    Image(systemName: icon(for: file))
                        .foregroundStyle(file.isDirectory ? Color.accentColor : .secondary)
                        .frame(width: 16)
                    Text(file.name)
                        .lineLimit(1)
                }
            }
            .width(min: 180, ideal: 320)

            TableColumn("Size", value: \.sortSize) { file in
                Text(file.sizeDescription)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 80)

            TableColumn("Modified", value: \.sortDate) { file in
                if let date = file.modified {
                    Text(date, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                        .foregroundStyle(.secondary)
                } else {
                    Text("--").foregroundStyle(.secondary)
                }
            }
            .width(min: 120, ideal: 150)

            TableColumn("Permissions") { file in
                Text(file.permissionString)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 100)

            TableColumn("Owner") { file in
                Text(file.owner ?? "")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 60, ideal: 110)
        }
        .contextMenu(forSelectionType: RemoteFile.ID.self) { ids in
            contextMenu(for: files(for: ids))
        } primaryAction: { ids in
            let targets = files(for: ids)
            if targets.count == 1, let file = targets.first, file.kind == .directory || file.kind == .symlink {
                Task { await model.open(file) }
            } else {
                download(targets)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let fileURLs = urls.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return false }
            Task { await model.upload(fileURLs) }
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    @ViewBuilder
    private func contextMenu(for targets: [RemoteFile]) -> some View {
        if targets.isEmpty {
            Button("New Folder…") { namePrompt = .newFolder(model) }
            Button("New File…") { namePrompt = .newFile(model) }
            Button("Upload Files…", action: chooseUpload)
            Divider()
            Button("Refresh") { Task { await model.refresh() } }
        } else {
            if targets.count == 1, let file = targets.first, file.isDirectory || file.kind == .symlink {
                Button("Open") { Task { await model.open(file) } }
            }
            if targets.count == 1, let file = targets.first, file.kind == .file || file.kind == .symlink {
                Button("Edit") { model.edit(file) }
            }
            Button("Download…") { download(targets) }
            if targets.count == 1, let file = targets.first, file.isDirectory {
                Button("Upload Into Folder…") { chooseUpload(into: file.path) }
            }
            Divider()
            if targets.count == 1, let file = targets.first {
                Button("Rename…") { namePrompt = .rename(model, file) }
                Button("Permissions…") { permissionsTarget = file }
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(targets.map(\.path).joined(separator: "\n"), forType: .string)
            }
            Divider()
            Button("Delete…", role: .destructive) { pendingDelete = targets }
        }
    }

    private var statusBar: some View {
        HStack {
            Text("\(model.files.count) items")
            if !selection.isEmpty {
                Text("· \(selection.count) selected")
            }
            Spacer()
            if model.isLoading {
                ProgressView().controlSize(.small)
            }
            if !sessionTransfers.isEmpty {
                Button {
                    showTransfers.toggle()
                } label: {
                    Label(transferStatus, systemImage: "arrow.up.arrow.down")
                        .foregroundStyle(sessionTransfers.contains { $0.state.isFailure } ? Color.red : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(showTransfers ? "Hide transfers" : "Show transfers")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }

    // MARK: Helpers

    private var sessionTransfers: [Transfer] {
        transfers.transfers(for: connectionID)
    }

    private var transferStatus: String {
        let active = sessionTransfers.filter { $0.state == .queued || $0.state.isActive }.count
        let failed = sessionTransfers.filter { $0.state.isFailure }.count
        var parts: [String] = []
        if active > 0 { parts.append("\(active) transferring") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "Transfers" : parts.joined(separator: " · ")
    }

    private var sortedFiles: [RemoteFile] {
        let sorted = model.files.sorted(using: sortOrder)
        // Folders first, like Finder's "Keep folders on top".
        return sorted.filter(\.isDirectory) + sorted.filter { !$0.isDirectory }
    }

    private var selectedFiles: [RemoteFile] {
        files(for: selection)
    }

    private func files(for ids: Set<RemoteFile.ID>) -> [RemoteFile] {
        model.files.filter { ids.contains($0.id) }
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete \"\(pendingDelete[0].name)\"?" : "Delete \(pendingDelete.count) items?"
    }

    private func icon(for file: RemoteFile) -> String {
        switch file.kind {
        case .directory: return "folder.fill"
        case .symlink: return "arrow.turn.up.right"
        case .other: return "questionmark.square"
        case .file:
            let ext = (file.name as NSString).pathExtension.lowercased()
            switch ext {
            case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg": return "photo"
            case "zip", "gz", "tgz", "bz2", "xz", "tar", "7z": return "doc.zipper"
            case "sh", "py", "rb", "js", "ts", "go", "rs", "swift", "c", "h", "java", "php": return "chevron.left.forwardslash.chevron.right"
            case "log", "txt", "md", "conf", "cfg", "ini", "yml", "yaml", "json", "xml", "toml": return "doc.text"
            default: return "doc"
            }
        }
    }

    private func chooseUpload() {
        chooseUpload(into: nil)
    }

    private func chooseUpload(into directory: String?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        panel.message = "Choose files or folders to upload to \(directory ?? model.path)"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await model.upload(urls, into: directory) }
    }

    private func download(_ targets: [RemoteFile]) {
        guard !targets.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Download Here"
        panel.message = targets.count == 1 ? "Download \"\(targets[0].name)\" to…" : "Download \(targets.count) items to…"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        Task { await model.download(targets, to: directory) }
    }
}

// MARK: - Name prompt (new folder, new file, rename)

enum NamePrompt: Identifiable {
    case newFolder(FileBrowserModel)
    case newFile(FileBrowserModel)
    case rename(FileBrowserModel, RemoteFile)

    var id: String {
        switch self {
        case .newFolder: return "folder"
        case .newFile: return "file"
        case .rename(_, let file): return "rename-\(file.path)"
        }
    }
}

private struct NamePromptView: View {
    let prompt: NamePrompt
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(commit)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear {
            if case .rename(_, let file) = prompt { name = file.name }
        }
    }

    private var isValid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.contains("/") && trimmed != "." && trimmed != ".."
    }

    private var title: String {
        switch prompt {
        case .newFolder: return "New Folder"
        case .newFile: return "New Empty File"
        case .rename(_, let file): return "Rename \"\(file.name)\""
        }
    }

    private var actionTitle: String {
        if case .rename = prompt { return "Rename" }
        return "Create"
    }

    private func commit() {
        guard isValid else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        switch prompt {
        case .newFolder(let model): Task { await model.createDirectory(named: trimmed) }
        case .newFile(let model): Task { await model.createFile(named: trimmed) }
        case .rename(let model, let file): Task { await model.rename(file, to: trimmed) }
        }
        dismiss()
    }
}

// MARK: - chmod editor

private struct PermissionsEditorView: View {
    let file: RemoteFile
    let onSave: (UInt32) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode: UInt32 = 0

    private let classes = [("Owner", 6), ("Group", 3), ("Others", 0)]
    private let bits = [("Read", 2), ("Write", 1), ("Execute", 0)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Permissions for \"\(file.name)\"").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    ForEach(bits, id: \.0) { Text($0.0).font(.caption).foregroundStyle(.secondary) }
                }
                ForEach(classes, id: \.0) { cls in
                    GridRow {
                        Text(cls.0)
                        ForEach(bits, id: \.0) { bit in
                            Toggle("", isOn: binding(shift: cls.1 + bit.1))
                                .labelsHidden()
                        }
                    }
                }
            }
            Text(String(format: "Octal: %03o", mode & 0o777))
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    onSave(mode)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { mode = file.permissions ?? 0o644 }
    }

    private func binding(shift: Int) -> Binding<Bool> {
        Binding(
            get: { mode & (1 << UInt32(shift)) != 0 },
            set: { on in
                if on { mode |= (1 << UInt32(shift)) } else { mode &= ~(1 << UInt32(shift)) }
            }
        )
    }
}
