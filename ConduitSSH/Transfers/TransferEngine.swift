import Foundation
import NIOCore
import Citadel

/// Executes one run of a `Transfer`. A run first builds a plan (every folder and file,
/// with sizes), then copies items one by one. In folder transfers a failing item is
/// recorded and the rest continue; a single-file transfer fails as a whole.
@MainActor
final class TransferEngine {
    /// Bytes per SFTP request. 32000 matches Citadel's write slicing and every server's limits.
    nonisolated static let chunkSize = 32_000
    /// SFTP requests kept in flight per file. One request at a time would cap
    /// throughput at chunk size / round trip time.
    nonisolated static let window = 16

    private struct PlanItem {
        /// Relative to the transfer root; "" is the root itself.
        let relativePath: String
        let isDirectory: Bool
        let size: UInt64
        let modified: Date?
        let localURL: URL
        let remotePath: String
    }

    private let transfer: Transfer
    private let sftp: SFTPClient
    private let queue: TransferQueue
    /// Remote directory listings used to detect conflicts on upload, keyed by directory path.
    private var remoteListings: [String: [String: RemoteFile]] = [:]

    private init(transfer: Transfer, sftp: SFTPClient, queue: TransferQueue) {
        self.transfer = transfer
        self.sftp = sftp
        self.queue = queue
    }

    static func run(_ transfer: Transfer, queue: TransferQueue) async {
        // Sandbox access to the chosen file/folder for the whole run. After a relaunch
        // only the URL resolved from the security-scoped bookmark grants it.
        let scope = transfer.accessScopeURL
        let accessing = scope?.startAccessingSecurityScopedResource() ?? false
        defer { if accessing { scope?.stopAccessingSecurityScopedResource() } }

        do {
            guard let session = transfer.session, session.state == .connected else {
                throw SessionError("Not connected.")
            }
            let sftp = try await session.fileBrowser.sftpClient()
            let engine = TransferEngine(transfer: transfer, sftp: sftp, queue: queue)
            try await engine.execute()
            try Task.checkCancellation()
            transfer.currentItem = ""
            if transfer.failedItems.isEmpty {
                transfer.state = .completed
                transfer.retryOnly = nil
            } else {
                transfer.state = .completedWithErrors
            }
        } catch {
            transfer.currentItem = ""
            if transfer.pauseRequested {
                // Partial data stays on disk / on the server for Resume.
                transfer.pauseRequested = false
                transfer.state = .paused
                return
            }
            // The queue may already have marked it failed (connection lost).
            if case .failed = transfer.state { return }
            if error is CancellationError || Task.isCancelled {
                transfer.state = .cancelled
            } else {
                transfer.state = .failed(ErrorDescription.describe(error))
            }
        }
    }

    // MARK: Run

    private func execute() async throws {
        let plan = filterForRetry(try await buildPlan())
        let files = plan.filter { !$0.isDirectory }
        transfer.filesTotal = files.count
        transfer.bytesTotal = Int64(clamping: files.reduce(UInt64(0)) { $0 + $1.size })
        transfer.state = .running

        var failedFolders: [String] = []
        for item in plan {
            try Task.checkCancellation()
            // Children of a folder that could not be created were reported with the folder.
            if failedFolders.contains(where: { isInside(item.relativePath, folder: $0) }) { continue }

            if item.isDirectory {
                do {
                    try await makeDirectory(item)
                } catch {
                    // Without the top folder nothing else can be transferred.
                    if item.relativePath.isEmpty { throw error }
                    try record(error, for: item, suffix: " Its contents were not transferred.")
                    failedFolders.append(item.relativePath)
                }
            } else {
                transfer.currentItem = item.relativePath.isEmpty ? transfer.name : item.relativePath
                do {
                    switch transfer.direction {
                    case .upload: try await uploadFile(item)
                    case .download: try await downloadFile(item)
                    }
                    transfer.filesDone += 1
                } catch {
                    try record(error, for: item)
                }
            }
        }
    }

    /// Decides whether an item error ends the transfer or is collected.
    private func record(_ error: Error, for item: PlanItem, suffix: String = "") throws {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        // A single file: the transfer itself fails with this error.
        guard transfer.isDirectory else { throw error }
        // Every following item would fail the same way.
        guard sftp.isActive else { throw SessionError("Connection lost.") }
        transfer.failedItems.append(.init(
            relativePath: item.relativePath,
            message: ErrorDescription.describe(error) + suffix
        ))
    }

    // MARK: Plan

    private func buildPlan() async throws -> [PlanItem] {
        switch transfer.direction {
        case .upload: return try planUpload()
        case .download: return try await planDownload()
        }
    }

    private func planUpload() throws -> [PlanItem] {
        let root = transfer.localURL
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        func item(_ url: URL, relative: String) throws -> PlanItem? {
            // Linked files are uploaded as files; linked folders inside the tree are skipped to avoid loops.
            let isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys))
            let isDirectory = values.isDirectory == true
            if isDirectory && isLink && !relative.isEmpty { return nil }
            if !isDirectory && values.isRegularFile != true { return nil }
            return PlanItem(
                relativePath: relative,
                isDirectory: isDirectory,
                size: UInt64(max(values.fileSize ?? 0, 0)),
                modified: values.contentModificationDate,
                localURL: url,
                remotePath: relative.isEmpty ? transfer.remotePath : RemotePath.join(transfer.remotePath, relative)
            )
        }

        guard let rootItem = try item(root, relative: "") else {
            throw SessionError("\"\(root.lastPathComponent)\" is not a regular file or folder.")
        }
        var plan = [rootItem]
        guard rootItem.isDirectory else { return plan }

        // Depth-first, parents before children.
        var stack: [(URL, String)] = [(root.resolvingSymlinksInPath(), "")]
        while let next = stack.popLast() {
            let (directory, relative) = next
            transfer.currentItem = relative.isEmpty ? transfer.name : relative
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            var subdirectories: [(URL, String)] = []
            for child in children {
                let childRelative = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
                guard let childItem = try? item(child, relative: childRelative) else { continue }
                plan.append(childItem)
                if childItem.isDirectory { subdirectories.append((child, childRelative)) }
            }
            stack.append(contentsOf: subdirectories.reversed())
        }
        return orderParentsFirst(plan)
    }

    private func planDownload() async throws -> [PlanItem] {
        let rootPath = transfer.remotePath
        if !transfer.isDirectory {
            // Follows symlinks, so a link to a file downloads the file.
            let attributes = try await sftp.getAttributes(at: rootPath)
            if let permissions = attributes.permissions, permissions & 0o170000 == 0o040000 {
                throw SessionError("\"\(transfer.name)\" is a folder link. Open it and download its contents instead.")
            }
            return [PlanItem(
                relativePath: "",
                isDirectory: false,
                size: attributes.size ?? 0,
                modified: attributes.accessModificationTime?.modificationTime,
                localURL: transfer.localURL,
                remotePath: rootPath
            )]
        }

        var plan = [PlanItem(relativePath: "", isDirectory: true, size: 0, modified: nil,
                             localURL: transfer.localURL, remotePath: rootPath)]
        var stack: [(String, String)] = [(rootPath, "")]
        while let next = stack.popLast() {
            let (directory, relative) = next
            try Task.checkCancellation()
            transfer.currentItem = relative.isEmpty ? transfer.name : relative
            let entries: [RemoteFile]
            do {
                entries = try await FileBrowserModel.list(directory, sftp: sftp)
            } catch {
                if relative.isEmpty { throw error }
                guard sftp.isActive else { throw SessionError("Connection lost.") }
                transfer.failedItems.append(.init(relativePath: relative, message: "Could not list folder: \(ErrorDescription.describe(error))"))
                continue
            }
            var subdirectories: [(String, String)] = []
            for entry in entries.sorted(by: { $0.name < $1.name }) {
                let childRelative = relative.isEmpty ? entry.name : relative + "/" + entry.name
                let localURL = transfer.localURL.appendingPathComponent(childRelative)
                switch entry.kind {
                case .directory:
                    plan.append(PlanItem(relativePath: childRelative, isDirectory: true, size: 0, modified: entry.modified,
                                         localURL: localURL, remotePath: entry.path))
                    subdirectories.append((entry.path, childRelative))
                case .file:
                    plan.append(PlanItem(relativePath: childRelative, isDirectory: false, size: entry.size ?? 0,
                                         modified: entry.modified, localURL: localURL, remotePath: entry.path))
                case .symlink, .other:
                    // Links inside folders are not followed, to avoid loops.
                    transfer.filesSkipped += 1
                }
            }
            stack.append(contentsOf: subdirectories.reversed())
        }
        return orderParentsFirst(plan)
    }

    /// A stable order where every folder comes before what it contains.
    private func orderParentsFirst(_ plan: [PlanItem]) -> [PlanItem] {
        plan.sorted { lhs, rhs in
            lhs.relativePath.split(separator: "/").lexicographicallyPrecedes(rhs.relativePath.split(separator: "/"))
        }
    }

    /// When retrying a partly failed folder, keep only the failed items, what is inside
    /// failed folders, and the folders leading to them.
    private func filterForRetry(_ plan: [PlanItem]) -> [PlanItem] {
        guard let only = transfer.retryOnly, !only.isEmpty else { return plan }
        return plan.filter { item in
            if only.contains(item.relativePath) { return true }
            if only.contains(where: { isInside(item.relativePath, folder: $0) }) { return true }
            if item.isDirectory, only.contains(where: { isInside($0, folder: item.relativePath) }) { return true }
            return false
        }
    }

    private func isInside(_ path: String, folder: String) -> Bool {
        if folder.isEmpty { return !path.isEmpty }
        return path.hasPrefix(folder + "/")
    }

    // MARK: Folders

    private func makeDirectory(_ item: PlanItem) async throws {
        switch transfer.direction {
        case .upload:
            do {
                try await sftp.createDirectory(atPath: item.remotePath)
                // Freshly created: nothing inside can conflict.
                remoteListings[item.remotePath] = [:]
            } catch {
                // Already there is fine (files inside are checked for conflicts); anything else is not.
                let attributes = try? await sftp.getAttributes(at: item.remotePath)
                guard let permissions = attributes?.permissions, permissions & 0o170000 == 0o040000 else {
                    throw error
                }
            }
        case .download:
            try FileManager.default.createDirectory(at: item.localURL, withIntermediateDirectories: true)
        }
    }

    // MARK: Conflicts

    private func decide(
        _ item: PlanItem,
        destination: String,
        existingSize: UInt64?,
        existingModified: Date?
    ) async throws -> ConflictAction {
        if let decision = transfer.conflictDecision { return decision }
        if let decision = queue.defaultConflictAction(for: transfer.direction) { return decision }
        guard let answer = await queue.ask(
            transfer: transfer,
            itemName: item.relativePath.isEmpty ? transfer.name : item.relativePath,
            destinationDescription: destination,
            existingSize: existingSize,
            existingModified: existingModified,
            incomingSize: item.size,
            incomingModified: item.modified
        ) else {
            throw CancellationError()
        }
        if answer.applyToAll { transfer.conflictDecision = answer.0 }
        return answer.0
    }

    private func skip(_ item: PlanItem) {
        transfer.filesSkipped += 1
        transfer.addSkippedBytes(Int64(clamping: item.size))
    }

    // MARK: Upload

    private func remoteEntries(in directory: String) async -> [String: RemoteFile] {
        if let cached = remoteListings[directory] { return cached }
        let entries = (try? await FileBrowserModel.list(directory, sftp: sftp)) ?? []
        let map = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        remoteListings[directory] = map
        return map
    }

    /// Bytes that may be unwritten below the end of an interrupted upload: at most this
    /// much data is ever in flight past the last confirmed contiguous offset.
    private static let resumeBackoff = UInt64(window * chunkSize)

    /// Hidden name an upload is written to before being renamed into place, so a
    /// half-uploaded file never looks complete.
    private static func partialName(for name: String) -> String {
        ".\(name).conduit-ssh-part"
    }

    private func uploadFile(_ item: PlanItem) async throws {
        let parent = RemotePath.parent(of: item.remotePath)
        var name = RemotePath.lastComponent(of: item.remotePath)
        var entries = await remoteEntries(in: parent)
        /// Set when continuing a file that already exists under its final name.
        var appendToExisting: UInt64?

        if let existing = entries[name] {
            if existing.isDirectory {
                throw SessionError("A folder with this name already exists on the server.")
            }
            let action = try await decide(
                item,
                destination: "\(transfer.connectionName):\(parent)",
                existingSize: existing.size,
                existingModified: existing.modified
            )
            switch action {
            case .skip:
                skip(item)
                return
            case .overwrite:
                break
            case .rename:
                name = uniqueName(for: name) { entries[$0] != nil }
            case .resume:
                // Our own uploads only appear under the final name once complete, so a
                // same-size file is done. A shorter one was left by another program.
                let have = existing.size ?? 0
                if have == item.size {
                    skip(item)
                    return
                }
                if have < item.size { appendToExisting = have }
            }
        }

        let target = RemotePath.join(parent, name)

        if let offset = appendToExisting {
            try await upload(item, to: target, from: offset)
        } else {
            let partial = RemotePath.join(parent, Self.partialName(for: name))
            var offset: UInt64 = 0
            if let leftover = entries[Self.partialName(for: name)] {
                let have = leftover.size ?? 0
                if transfer.conflictDecision == .resume, have > 0, have <= item.size {
                    // Chunks complete out of order, so the tail of an interrupted upload
                    // can have gaps. Rewrite the last window to be safe.
                    offset = have > Self.resumeBackoff ? have - Self.resumeBackoff : 0
                }
            }
            try await upload(item, to: partial, from: offset)
            if entries[name] != nil {
                // SFTP v3 rename does not replace an existing file.
                try? await sftp.remove(at: target)
            }
            try await sftp.rename(at: partial, to: target)
            entries[Self.partialName(for: name)] = nil
        }

        entries[name] = RemoteFile(name: name, path: target, kind: .file, size: item.size,
                                   modified: Date(), permissions: nil, owner: nil)
        remoteListings[parent] = entries
    }

    private func upload(_ item: PlanItem, to remotePath: String, from startOffset: UInt64) async throws {
        let handle = try FileHandle(forReadingFrom: item.localURL)
        defer { try? handle.close() }
        if startOffset > 0 {
            try handle.seek(toOffset: startOffset)
            transfer.addSkippedBytes(Int64(clamping: startOffset))
        }

        let file: SFTPFile
        if startOffset > 0 {
            // No .create: if the partial vanished, fail and start over rather than
            // write at an offset into a new, empty file.
            file = try await sftp.openFile(filePath: remotePath, flags: [.write])
        } else {
            var attributes = SFTPFileAttributes()
            if let permissions = (try? FileManager.default.attributesOfItem(atPath: item.localURL.path)[.posixPermissions] as? NSNumber)?.uint32Value {
                attributes.permissions = permissions & 0o777
            }
            file = try await sftp.openFile(filePath: remotePath, flags: [.write, .create, .truncate], attributes: attributes)
        }

        do {
            var nextOffset = startOffset
            // Everything below `confirmed` is known to be written. New chunks are never
            // sent more than one window past it, which bounds where gaps can be.
            var confirmed = startOffset
            var completedAhead: [UInt64: Int] = [:]
            var reachedEnd = false
            let limit = Self.resumeBackoff
            let transfer = self.transfer
            try await withThrowingTaskGroup(of: (UInt64, Int).self) { group in
                var inFlight = 0
                while true {
                    while !reachedEnd && inFlight < Self.window && nextOffset < confirmed + limit {
                        try Task.checkCancellation()
                        let data = try handle.read(upToCount: Self.chunkSize) ?? Data()
                        if data.isEmpty {
                            reachedEnd = true
                            break
                        }
                        let chunkOffset = nextOffset
                        nextOffset += UInt64(data.count)
                        inFlight += 1
                        group.addTask {
                            try await file.write(ByteBuffer(bytes: data), at: chunkOffset)
                            return (chunkOffset, data.count)
                        }
                    }
                    guard let result = try await group.next() else { break }
                    inFlight -= 1
                    transfer.bytesDone += Int64(result.1)
                    completedAhead[result.0] = result.1
                    while let length = completedAhead.removeValue(forKey: confirmed) {
                        confirmed += UInt64(length)
                    }
                    if reachedEnd && inFlight == 0 { break }
                }
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    // MARK: Download

    private func downloadFile(_ item: PlanItem) async throws {
        let fileManager = FileManager.default
        var destination = item.localURL
        var isDirectory: ObjCBool = false

        enum Mode {
            /// Write to "<name>.download" from `offset`, then move into place.
            case partial(offset: UInt64)
            /// Append to the existing destination file.
            case appendExisting(offset: UInt64)
        }
        var mode = Mode.partial(offset: 0)

        if fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                throw SessionError("A folder with this name already exists on this Mac.")
            }
            let attributes = try? fileManager.attributesOfItem(atPath: destination.path)
            let have = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
            let action = try await decide(
                item,
                destination: destination.deletingLastPathComponent().path,
                existingSize: have,
                existingModified: attributes?[.modificationDate] as? Date
            )
            switch action {
            case .skip:
                skip(item)
                return
            case .overwrite:
                break
            case .rename:
                let directory = destination.deletingLastPathComponent()
                let name = uniqueName(for: destination.lastPathComponent) {
                    fileManager.fileExists(atPath: directory.appendingPathComponent($0).path)
                }
                destination = directory.appendingPathComponent(name)
            case .resume:
                if have == item.size {
                    skip(item)
                    return
                }
                if have < item.size { mode = .appendExisting(offset: have) }
            }
        }

        let partialURL = destination.appendingPathExtension("download")
        if case .partial = mode, fileManager.fileExists(atPath: partialURL.path) {
            // A leftover partial from an earlier attempt is only continued when resuming.
            let have = ((try? fileManager.attributesOfItem(atPath: partialURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            if transfer.conflictDecision == .resume && have > 0 && have < item.size {
                mode = .partial(offset: have)
            } else {
                try? fileManager.removeItem(at: partialURL)
            }
        }

        switch mode {
        case .partial(let offset):
            try await download(item.remotePath, into: partialURL, from: offset)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: partialURL, to: destination)
        case .appendExisting(let offset):
            try await download(item.remotePath, into: destination, from: offset)
        }
    }

    /// Downloads into `fileURL`, starting at `startOffset` (0 creates or truncates the file).
    /// On failure the partial data is kept so a retry can resume.
    private func download(_ remotePath: String, into fileURL: URL, from startOffset: UInt64) async throws {
        let fileManager = FileManager.default
        if startOffset == 0 || !fileManager.fileExists(atPath: fileURL.path) {
            guard fileManager.createFile(atPath: fileURL.path, contents: nil) else {
                throw SessionError("Could not create \(fileURL.lastPathComponent) in \(fileURL.deletingLastPathComponent().path).")
            }
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        if startOffset > 0 {
            transfer.addSkippedBytes(Int64(clamping: startOffset))
        }

        let file = try await sftp.openFile(filePath: remotePath, flags: .read)
        do {
            let size = try await file.readAttributes().size ?? 0
            var nextOffset = startOffset
            // Chunks arrive out of order but are written strictly in order, so the file on
            // disk is always a complete prefix and can be resumed from its size.
            var written = startOffset
            var arrived: [UInt64: ByteBuffer] = [:]
            try handle.seek(toOffset: startOffset)
            let transfer = self.transfer
            try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
                var inFlight = 0
                while true {
                    // Also bounded by what is written, so buffered chunks stay within one window.
                    while nextOffset < size && inFlight < Self.window && nextOffset < written + Self.resumeBackoff {
                        try Task.checkCancellation()
                        let offset = nextOffset
                        let length = UInt32(min(UInt64(Self.chunkSize), size - offset))
                        nextOffset += UInt64(length)
                        inFlight += 1
                        group.addTask {
                            (offset, try await Self.readFully(file, offset: offset, length: length))
                        }
                    }
                    guard let chunk = try await group.next() else { break }
                    inFlight -= 1
                    arrived[chunk.0] = chunk.1
                    while let buffer = arrived.removeValue(forKey: written) {
                        try handle.write(contentsOf: Data(buffer.readableBytesView))
                        written += UInt64(buffer.readableBytes)
                        transfer.bytesDone += Int64(buffer.readableBytes)
                        // A short read means the file shrank; stop at what we have.
                        if buffer.readableBytes == 0 { break }
                    }
                    if nextOffset >= size && inFlight == 0 { break }
                }
            }
            // Files that grew after we read their size (logs, etc.): read the rest sequentially.
            var tailOffset = written
            while true {
                try Task.checkCancellation()
                let buffer = try await file.read(from: tailOffset, length: UInt32(Self.chunkSize))
                if buffer.readableBytes == 0 { break }
                try handle.seek(toOffset: tailOffset)
                try handle.write(contentsOf: Data(buffer.readableBytesView))
                tailOffset += UInt64(buffer.readableBytes)
                transfer.bytesDone += Int64(buffer.readableBytes)
            }
            // A resumed file that was longer than the remote one must not keep stale bytes.
            try handle.truncate(atOffset: tailOffset)
            try? await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// Servers may return fewer bytes than asked; keep reading until the range is filled or EOF.
    nonisolated private static func readFully(_ file: SFTPFile, offset: UInt64, length: UInt32) async throws -> ByteBuffer {
        var result = try await file.read(from: offset, length: length)
        while result.readableBytes < Int(length) {
            let got = UInt64(result.readableBytes)
            var more = try await file.read(from: offset + got, length: length - UInt32(got))
            if more.readableBytes == 0 { break }
            result.writeBuffer(&more)
        }
        return result
    }

    // MARK: Helpers

    /// "file.txt" → "file 2.txt", "file 3.txt", … until `exists` is false.
    private func uniqueName(for name: String, exists: (String) -> Bool) -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        var candidate = name
        while exists(candidate) {
            candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            counter += 1
        }
        return candidate
    }
}
