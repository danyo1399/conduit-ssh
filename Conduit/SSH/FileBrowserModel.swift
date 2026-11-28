import Foundation
import Citadel

/// State for the SFTP file browser of one session.
@MainActor
final class FileBrowserModel: ObservableObject {
    @Published private(set) var path: String = ""
    @Published private(set) var files: [RemoteFile] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    @Published var showHidden = false {
        didSet { applyFilter() }
    }
    @Published var filterText = "" {
        didSet { applyFilter() }
    }
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false

    private var allFiles: [RemoteFile] = []
    private var sftp: SFTPClient?
    private var opening: Task<SFTPClient, Error>?
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    private unowned let session: SSHSession

    init(session: SSHSession) {
        self.session = session
    }

    func reset() {
        let old = sftp
        sftp = nil
        path = ""
        allFiles = []
        files = []
        backStack = []
        forwardStack = []
        updateHistoryFlags()
        Task { try? await old?.close() }
    }

    /// An SFTP subsystem channel, opened on first use and shared by the browser and
    /// all transfers. Concurrent callers wait for the same open request.
    func sftpClient() async throws -> SFTPClient {
        if let sftp, sftp.isActive { return sftp }
        if let opening { return try await opening.value }
        guard let client = session.client else {
            throw SessionError("Not connected.")
        }
        let task = Task { try await client.openSFTP() }
        opening = task
        defer { opening = nil }
        let opened = try await task.value
        sftp = opened
        return opened
    }

    /// Opens the initial directory the first time the browser is shown.
    func loadIfNeeded() async {
        guard path.isEmpty, session.state == .connected else { return }
        do {
            let sftp = try await sftpClient()
            let configured = session.connection.initialRemotePath.trimmingCharacters(in: .whitespaces)
            let start = try await sftp.getRealPath(atPath: configured.isEmpty ? "." : configured)
            await load(start, recordHistory: false)
        } catch {
            errorMessage = ErrorDescription.describe(error)
        }
    }

    func navigate(to newPath: String) async {
        await load(newPath, recordHistory: true)
    }

    func refresh() async {
        guard !path.isEmpty else { return await loadIfNeeded() }
        await load(path, recordHistory: false)
    }

    func goUp() async {
        guard !path.isEmpty, path != "/" else { return }
        await navigate(to: RemotePath.parent(of: path))
    }

    func goBack() async {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(path)
        await load(previous, recordHistory: false)
    }

    func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(path)
        await load(next, recordHistory: false)
    }

    /// Opens a directory, or a symlink that points at one.
    func open(_ file: RemoteFile) async {
        switch file.kind {
        case .directory:
            await navigate(to: file.path)
        case .symlink:
            do {
                let sftp = try await sftpClient()
                let target = try await sftp.getRealPath(atPath: file.path)
                let attributes = try await sftp.getAttributes(at: target)
                if let permissions = attributes.permissions, permissions & 0o170000 == 0o040000 {
                    await navigate(to: target)
                }
            } catch {
                errorMessage = ErrorDescription.describe(error)
            }
        default:
            break
        }
    }

    private func load(_ newPath: String, recordHistory: Bool) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let sftp = try await sftpClient()
            let entries = try await Self.list(newPath, sftp: sftp)
            if recordHistory, !path.isEmpty, path != newPath {
                backStack.append(path)
                forwardStack.removeAll()
            }
            path = newPath
            allFiles = entries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            applyFilter()
            errorMessage = nil
        } catch {
            errorMessage = ErrorDescription.describe(error)
        }
        updateHistoryFlags()
    }

    private func applyFilter() {
        let needle = filterText.trimmingCharacters(in: .whitespaces)
        files = allFiles.filter { file in
            (showHidden || !file.name.hasPrefix("."))
                && (needle.isEmpty || file.name.localizedCaseInsensitiveContains(needle))
        }
    }

    private func updateHistoryFlags() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
    }

    // MARK: File operations

    func createDirectory(named name: String) async {
        guard !name.isEmpty, !path.isEmpty else { return }
        await perform {
            try await $0.createDirectory(atPath: RemotePath.join(self.path, name))
        }
    }

    func createFile(named name: String) async {
        guard !name.isEmpty, !path.isEmpty else { return }
        await perform {
            let file = try await $0.openFile(
                filePath: RemotePath.join(self.path, name),
                flags: [.write, .create, .forceCreate]
            )
            try await file.close()
        }
    }

    func rename(_ file: RemoteFile, to newName: String) async {
        guard !newName.isEmpty, newName != file.name else { return }
        let destination = RemotePath.join(RemotePath.parent(of: file.path), newName)
        await perform {
            try await $0.rename(at: file.path, to: destination)
        }
    }

    func delete(_ targets: [RemoteFile]) async {
        await perform { sftp in
            for file in targets {
                try await Self.deleteRecursively(file, sftp: sftp)
            }
        }
    }

    func setPermissions(_ file: RemoteFile, to mode: UInt32) async {
        await perform { sftp in
            var attributes = SFTPFileAttributes()
            attributes.permissions = mode
            try await sftp.setAttributes(at: file.path, to: attributes)
        }
    }

    /// Adds uploads to the shared transfer queue.
    func upload(_ urls: [URL], into directory: String? = nil) async {
        guard !urls.isEmpty, !path.isEmpty else { return }
        TransferQueue.shared.enqueueUploads(urls, to: directory ?? path, session: session)
    }

    /// Adds downloads to the shared transfer queue.
    func download(_ targets: [RemoteFile], to directory: URL) async {
        queueDownloads(targets, to: directory)
    }

    /// Adds downloads to the shared transfer queue and returns the new transfers.
    @discardableResult
    func queueDownloads(_ targets: [RemoteFile], to directory: URL) -> [Transfer] {
        guard !targets.isEmpty else { return [] }
        return TransferQueue.shared.enqueueDownloads(targets, to: directory, session: session)
    }

    /// Opens a file in a text editor window. Saving there uploads it back.
    func edit(_ file: RemoteFile) {
        RemoteEditorController.open(file, session: session)
    }

    /// Refreshes the listing when an upload landed in the folder being shown.
    func transferDidFinish(remotePath: String) {
        let parent = RemotePath.parent(of: remotePath)
        guard !path.isEmpty, parent == path || remotePath == path else { return }
        Task { await refresh() }
    }

    private func perform(_ operation: (SFTPClient) async throws -> Void) async {
        do {
            let sftp = try await sftpClient()
            try await operation(sftp)
        } catch {
            errorMessage = ErrorDescription.describe(error)
        }
        await refresh()
    }

    private static func deleteRecursively(_ file: RemoteFile, sftp: SFTPClient) async throws {
        if file.kind == .directory {
            for child in try await list(file.path, sftp: sftp) {
                try await deleteRecursively(child, sftp: sftp)
            }
            try await sftp.rmdir(at: file.path)
        } else {
            try await sftp.remove(at: file.path)
        }
    }

    // MARK: Listing

    /// Directory entries without "." and "..".
    nonisolated static func list(_ directory: String, sftp: SFTPClient) async throws -> [RemoteFile] {
        let names = try await sftp.listDirectory(atPath: directory)
        var result: [RemoteFile] = []
        for name in names {
            for component in name.components where component.filename != "." && component.filename != ".." {
                result.append(makeFile(component, in: directory))
            }
        }
        return result
    }

    nonisolated private static func makeFile(_ component: SFTPPathComponent, in directory: String) -> RemoteFile {
        let attributes = component.attributes
        let kind: RemoteFile.Kind
        if let permissions = attributes.permissions {
            switch permissions & 0o170000 {
            case 0o040000: kind = .directory
            case 0o100000: kind = .file
            case 0o120000: kind = .symlink
            default: kind = .other
            }
        } else if component.longname.hasPrefix("d") {
            kind = .directory
        } else {
            kind = .file
        }

        // longname is `ls -l` output: "drwxr-xr-x  2 owner group 4096 Jan 1 00:00 name".
        let fields = component.longname.split(separator: " ", omittingEmptySubsequences: true)
        let owner = fields.count > 3 ? "\(fields[2]):\(fields[3])" : attributes.uidgid.map { "\($0.userId):\($0.groupId)" }

        return RemoteFile(
            name: component.filename,
            path: RemotePath.join(directory, component.filename),
            kind: kind,
            size: attributes.size,
            modified: attributes.accessModificationTime?.modificationTime,
            permissions: attributes.permissions.map { $0 & 0o7777 },
            owner: owner
        )
    }
}
