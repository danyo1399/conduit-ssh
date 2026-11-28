import AppKit
import SwiftUI

/// An entry in the file browser's context menu.
enum FileMenuItem {
    case action(String, () -> Void)
    case separator
}

/// The file browser's list of remote files.
///
/// It is an `NSTableView` rather than a SwiftUI `Table` because rows dragged out of it
/// are file promises (`NSFilePromiseProvider`): Finder tells us which folder they were
/// dropped in, and the download is added to the transfer queue for that folder. SwiftUI
/// drags can only hand over finished files or data.
struct RemoteFileTable: NSViewRepresentable {
    let files: [RemoteFile]
    @Binding var selection: Set<RemoteFile.ID>
    /// The browser the files belong to. Dragged-out rows are downloaded through it.
    let model: FileBrowserModel
    /// Context menu for the clicked rows (empty when clicking below the rows).
    let menuItems: ([RemoteFile]) -> [FileMenuItem]
    /// Double-click or Return.
    let onOpen: ([RemoteFile]) -> Void
    /// Files dropped from Finder. The folder is set when they were dropped onto a folder row,
    /// nil when dropped anywhere else (upload to the folder being shown).
    let onUpload: ([URL], String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = RemoteFileTableView()
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 22

        for column in RemoteFileColumn.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.minWidth = column.minWidth
            tableColumn.width = column.idealWidth
            if let key = column.sortKey {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            }
            table.addTableColumn(tableColumn)
        }

        coordinator.tableView = table
        table.dataSource = coordinator
        table.delegate = coordinator
        table.sortDescriptors = [NSSortDescriptor(key: RemoteFileColumn.name.sortKey, ascending: true)]
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.onReturn = { [weak coordinator] in coordinator?.openSelection() }

        let menu = NSMenu()
        menu.delegate = coordinator
        table.menu = menu

        // Drag out to Finder as file promises; drop files from Finder in to upload.
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.registerForDraggedTypes([.fileURL])

        let scrollView = NSScrollView()
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: RemoteFileTable
        weak var tableView: NSTableView?
        /// The files as shown: sorted, folders first.
        private var rows: [RemoteFile] = []
        private var sourceFiles: [RemoteFile] = []
        /// Set while SwiftUI pushes state into the table, so the table doesn't echo it back.
        private var isApplyingUpdate = false

        init(parent: RemoteFileTable) {
            self.parent = parent
        }

        func update(from parent: RemoteFileTable) {
            self.parent = parent
            guard let tableView else { return }
            isApplyingUpdate = true
            defer { isApplyingUpdate = false }

            if parent.files != sourceFiles {
                sourceFiles = parent.files
                sortRows()
                tableView.reloadData()
            }
            let wanted = indexes(for: parent.selection)
            if wanted != tableView.selectedRowIndexes {
                tableView.selectRowIndexes(wanted, byExtendingSelection: false)
            }
            // Selected files that are no longer listed drop out of the selection.
            if selectedIDs != parent.selection {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let ids = self.selectedIDs
                        if ids != self.parent.selection { self.parent.selection = ids }
                    }
                }
            }
        }

        // MARK: Rows

        private var selectedIDs: Set<RemoteFile.ID> {
            guard let tableView else { return [] }
            return Set(tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        }

        private func indexes(for ids: Set<RemoteFile.ID>) -> IndexSet {
            guard !ids.isEmpty else { return IndexSet() }
            return IndexSet(rows.indices.filter { ids.contains(rows[$0].id) })
        }

        private func sortRows() {
            let descriptor = tableView?.sortDescriptors.first
            let key = descriptor?.key ?? RemoteFileColumn.name.sortKey
            let ascending = descriptor?.ascending ?? true
            let sorted = sourceFiles.sorted { lhs, rhs in
                var order = ComparisonResult.orderedSame
                if key == RemoteFileColumn.size.sortKey {
                    order = Self.compare(lhs.sortSize, rhs.sortSize)
                } else if key == RemoteFileColumn.modified.sortKey {
                    order = Self.compare(lhs.sortDate, rhs.sortDate)
                }
                if order == .orderedSame { order = lhs.name.localizedStandardCompare(rhs.name) }
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }
            // Folders first, like Finder's "Keep folders on top".
            rows = sorted.filter(\.isDirectory) + sorted.filter { !$0.isDirectory }
        }

        private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
            lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
        }

        /// The rows a click applies to: the whole selection if the clicked row is part of it,
        /// otherwise just the clicked row (as in Finder).
        private func clickedTargets(in tableView: NSTableView) -> [RemoteFile] {
            let clicked = tableView.clickedRow
            guard rows.indices.contains(clicked) else { return [] }
            guard tableView.selectedRowIndexes.contains(clicked) else { return [rows[clicked]] }
            return tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        }

        // MARK: Actions

        @objc func doubleClicked(_ sender: NSTableView) {
            let targets = clickedTargets(in: sender)
            if !targets.isEmpty { parent.onOpen(targets) }
        }

        func openSelection() {
            guard let tableView else { return }
            let targets = tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            if !targets.isEmpty { parent.onOpen(targets) }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let tableView else { return }
            for item in parent.menuItems(clickedTargets(in: tableView)) {
                switch item {
                case .separator:
                    menu.addItem(.separator())
                case .action(let title, let handler):
                    menu.addItem(ClosureMenuItem(title: title, handler: handler))
                }
            }
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            let selected = selectedIDs
            sortRows()
            tableView.reloadData()
            isApplyingUpdate = true
            tableView.selectRowIndexes(indexes(for: selected), byExtendingSelection: false)
            isApplyingUpdate = false
        }

        /// Each dragged row is a file promise. When it is dropped on a Finder folder, the
        /// download is queued into that folder (see `DragOutDownloads`).
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard rows.indices.contains(row) else { return nil }
            let file = rows[row]
            guard file.kind != .other else { return nil }
            return RemoteFilePromiseDelegate.provider(for: file, model: parent.model)
        }

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            // Our own rows are remote files, not something to upload.
            if info.draggingSource is RemoteFileTableView { return [] }
            guard info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: Self.fileURLsOnly) else {
                return []
            }
            if dropOperation == .on, rows.indices.contains(row), rows[row].isDirectory {
                return .copy
            }
            // Anywhere else: upload into the folder being shown (highlights the whole list).
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            let objects = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: Self.fileURLsOnly) ?? []
            let urls = objects.compactMap { $0 as? URL }
            guard !urls.isEmpty else { return false }
            let folder = dropOperation == .on && rows.indices.contains(row) && rows[row].isDirectory ? rows[row].path : nil
            parent.onUpload(urls, folder)
            return true
        }

        private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

        // MARK: Delegate

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingUpdate else { return }
            let ids = selectedIDs
            if ids != parent.selection { parent.selection = ids }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = RemoteFileColumn(identifier: tableColumn.identifier),
                  rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? RemoteFileCellView
                ?? RemoteFileCellView(column: column)
            cell.show(rows[row])
            return cell
        }
    }
}

// MARK: - Columns

enum RemoteFileColumn: String, CaseIterable {
    case name, size, modified, permissions, owner

    init?(identifier: NSUserInterfaceItemIdentifier) {
        self.init(rawValue: identifier.rawValue)
    }

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

    var title: String {
        switch self {
        case .name: return "Name"
        case .size: return "Size"
        case .modified: return "Modified"
        case .permissions: return "Permissions"
        case .owner: return "Owner"
        }
    }

    var minWidth: CGFloat {
        switch self {
        case .name: return 180
        case .size: return 60
        case .modified: return 120
        case .permissions: return 90
        case .owner: return 60
        }
    }

    var idealWidth: CGFloat {
        switch self {
        case .name: return 320
        case .size: return 80
        case .modified: return 150
        case .permissions: return 100
        case .owner: return 110
        }
    }

    /// Sortable columns only.
    var sortKey: String? {
        switch self {
        case .name, .size, .modified: return rawValue
        case .permissions, .owner: return nil
        }
    }
}

// MARK: - Views

final class RemoteFileTableView: NSTableView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        // Return and Enter open, like a double-click.
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class RemoteFileCellView: NSTableCellView {
    private let column: RemoteFileColumn

    init(column: RemoteFileColumn) {
        self.column = column
        super.init(frame: .zero)
        identifier = column.identifier

        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        switch column {
        case .name:
            label.textColor = .labelColor
        case .size:
            label.textColor = .secondaryLabelColor
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        case .permissions:
            label.textColor = .secondaryLabelColor
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        case .modified, .owner:
            label.textColor = .secondaryLabelColor
        }
        addSubview(label)
        textField = label

        if column == .name {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyDown
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(_ file: RemoteFile) {
        switch column {
        case .name:
            textField?.stringValue = file.name
            imageView?.image = NSImage(systemSymbolName: file.symbolName, accessibilityDescription: nil)
            imageView?.contentTintColor = file.isDirectory ? .controlAccentColor : .secondaryLabelColor
        case .size:
            textField?.stringValue = file.sizeDescription
        case .modified:
            textField?.stringValue = file.modified.map {
                $0.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
            } ?? "--"
        case .permissions:
            textField?.stringValue = file.permissionString
        case .owner:
            textField?.stringValue = file.owner ?? ""
        }
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}

extension RemoteFile {
    /// SF Symbol shown next to the name.
    var symbolName: String {
        switch kind {
        case .directory: return "folder.fill"
        case .symlink: return "arrow.turn.up.right"
        case .other: return "questionmark.square"
        case .file:
            let ext = (name as NSString).pathExtension.lowercased()
            switch ext {
            case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg": return "photo"
            case "zip", "gz", "tgz", "bz2", "xz", "tar", "7z": return "doc.zipper"
            case "sh", "py", "rb", "js", "ts", "go", "rs", "swift", "c", "h", "java", "php":
                return "chevron.left.forwardslash.chevron.right"
            case "log", "txt", "md", "conf", "cfg", "ini", "yml", "yaml", "json", "xml", "toml": return "doc.text"
            default: return "doc"
            }
        }
    }
}
