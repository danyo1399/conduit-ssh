import Foundation
import NIOCore
import Citadel

/// One upload or download, observed by the Transfers panel.
@MainActor
final class Transfer: ObservableObject, Identifiable {
    enum Direction { case upload, download }
    enum State: Equatable {
        case queued, running, completed, cancelled
        case failed(String)
    }

    let id = UUID()
    let direction: Direction
    let name: String
    let source: String
    let destination: String
    @Published var state: State = .queued
    @Published var bytesTotal: Int64 = 0
    @Published var bytesDone: Int64 = 0
    @Published var currentItem: String = ""
    let startedAt = Date()
    var task: Task<Void, Never>?

    init(direction: Direction, name: String, source: String, destination: String) {
        self.direction = direction
        self.name = name
        self.source = source
        self.destination = destination
    }

    var fraction: Double {
        guard bytesTotal > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(bytesDone) / Double(bytesTotal))
    }

    var isFinished: Bool {
        switch state {
        case .completed, .cancelled, .failed: return true
        default: return false
        }
    }

    var speedDescription: String {
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed > 0.5, bytesDone > 0 else { return "" }
        let perSecond = Int64(Double(bytesDone) / elapsed)
        return ByteCountFormatter.string(fromByteCount: perSecond, countStyle: .file) + "/s"
    }

    func cancel() {
        task?.cancel()
        if !isFinished { state = .cancelled }
    }
}

/// Runs SFTP transfers. Reads and writes are pipelined (several requests in flight)
/// because one-request-at-a-time SFTP is limited to chunk size / round trip time.
@MainActor
final class TransferManager: ObservableObject {
    @Published private(set) var transfers: [Transfer] = []

    /// Bytes per SFTP request. 32000 matches Citadel's write slicing and every server's limits.
    nonisolated static let chunkSize = 32_000
    /// SFTP requests kept in flight per file.
    nonisolated static let window = 16

    var activeCount: Int {
        transfers.filter { !$0.isFinished }.count
    }

    func clearFinished() {
        transfers.removeAll { $0.isFinished }
    }

    func cancelAll() {
        for transfer in transfers where !transfer.isFinished {
            transfer.cancel()
        }
    }

    // MARK: Upload

    /// Upload local files or folders into `remoteDirectory`.
    func upload(
        _ urls: [URL],
        to remoteDirectory: String,
        sftp: SFTPClient,
        completion: @escaping @MainActor () -> Void
    ) {
        for url in urls {
            let name = url.lastPathComponent
            let destination = RemotePath.join(remoteDirectory, name)
            let transfer = Transfer(direction: .upload, name: name, source: url.path, destination: destination)
            transfers.insert(transfer, at: 0)

            transfer.task = Task {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                transfer.state = .running
                do {
                    transfer.bytesTotal = Self.localSize(of: url)
                    try await Self.uploadItem(at: url, to: destination, sftp: sftp, transfer: transfer)
                    transfer.state = .completed
                } catch {
                    transfer.state = Task.isCancelled ? .cancelled : .failed(ErrorDescription.describe(error))
                }
                completion()
            }
        }
    }

    private static func uploadItem(at url: URL, to remotePath: String, sftp: SFTPClient, transfer: Transfer) async throws {
        try Task.checkCancellation()
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isDirectory == true {
            do {
                try await sftp.createDirectory(atPath: remotePath)
            } catch {
                // Fine if it already exists; anything else will surface on the first file.
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: []
            )
            for child in children {
                try await uploadItem(at: child, to: RemotePath.join(remotePath, child.lastPathComponent), sftp: sftp, transfer: transfer)
            }
        } else {
            transfer.currentItem = url.lastPathComponent
            try await uploadFile(at: url, to: remotePath, sftp: sftp, transfer: transfer)
        }
    }

    private static func uploadFile(at url: URL, to remotePath: String, sftp: SFTPClient, transfer: Transfer) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.uint32Value
        var attributes = SFTPFileAttributes()
        if let permissions { attributes.permissions = permissions & 0o777 }

        let file = try await sftp.openFile(
            filePath: remotePath,
            flags: [.write, .create, .truncate],
            attributes: attributes
        )
        do {
            var offset: UInt64 = 0
            var reachedEnd = false
            try await withThrowingTaskGroup(of: Int.self) { group in
                var inFlight = 0
                while true {
                    while !reachedEnd && inFlight < window {
                        try Task.checkCancellation()
                        let data = try handle.read(upToCount: chunkSize) ?? Data()
                        if data.isEmpty {
                            reachedEnd = true
                            break
                        }
                        let chunkOffset = offset
                        offset += UInt64(data.count)
                        inFlight += 1
                        group.addTask {
                            try await file.write(ByteBuffer(bytes: data), at: chunkOffset)
                            return data.count
                        }
                    }
                    guard let written = try await group.next() else { break }
                    inFlight -= 1
                    transfer.bytesDone += Int64(written)
                    if reachedEnd && inFlight == 0 { break }
                }
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    private static func localSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if values?.isDirectory == true {
            var total: Int64 = 0
            if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
                for case let child as URL in enumerator {
                    let childValues = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if childValues?.isRegularFile == true {
                        total += Int64(childValues?.fileSize ?? 0)
                    }
                }
            }
            return total
        }
        return Int64(values?.fileSize ?? 0)
    }

    // MARK: Download

    /// Download remote files or folders into the local folder `localDirectory`.
    func download(
        _ files: [RemoteFile],
        to localDirectory: URL,
        sftp: SFTPClient
    ) {
        for remote in files {
            let destination = Self.uniqueURL(in: localDirectory, name: remote.name)
            let transfer = Transfer(direction: .download, name: remote.name, source: remote.path, destination: destination.path)
            transfers.insert(transfer, at: 0)

            transfer.task = Task {
                let accessing = localDirectory.startAccessingSecurityScopedResource()
                defer { if accessing { localDirectory.stopAccessingSecurityScopedResource() } }
                transfer.state = .running
                do {
                    if remote.isDirectory {
                        transfer.bytesTotal = (try? await Self.remoteSize(of: remote.path, sftp: sftp)) ?? 0
                        try await Self.downloadDirectory(remote.path, to: destination, sftp: sftp, transfer: transfer)
                    } else {
                        transfer.bytesTotal = Int64(remote.size ?? 0)
                        try await Self.downloadFile(remote.path, to: destination, sftp: sftp, transfer: transfer)
                    }
                    transfer.state = .completed
                } catch {
                    transfer.state = Task.isCancelled ? .cancelled : .failed(ErrorDescription.describe(error))
                }
            }
        }
    }

    private static func downloadDirectory(_ remotePath: String, to localURL: URL, sftp: SFTPClient, transfer: Transfer) async throws {
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
        for entry in try await FileBrowserModel.list(remotePath, sftp: sftp) {
            try Task.checkCancellation()
            let childURL = localURL.appendingPathComponent(entry.name)
            switch entry.kind {
            case .directory:
                try await downloadDirectory(entry.path, to: childURL, sftp: sftp, transfer: transfer)
            case .file:
                try await downloadFile(entry.path, to: childURL, sftp: sftp, transfer: transfer)
            case .symlink, .other:
                continue // Not followed, to avoid loops.
            }
        }
    }

    private static func downloadFile(_ remotePath: String, to localURL: URL, sftp: SFTPClient, transfer: Transfer) async throws {
        transfer.currentItem = RemotePath.lastComponent(of: remotePath)
        let file = try await sftp.openFile(filePath: remotePath, flags: .read)
        let partialURL = localURL.appendingPathExtension("download")
        FileManager.default.createFile(atPath: partialURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partialURL)

        do {
            let size = try await file.readAttributes().size ?? 0
            var nextOffset: UInt64 = 0
            try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
                var inFlight = 0
                while true {
                    while nextOffset < size && inFlight < window {
                        try Task.checkCancellation()
                        let offset = nextOffset
                        let length = UInt32(min(UInt64(chunkSize), size - offset))
                        nextOffset += UInt64(length)
                        inFlight += 1
                        group.addTask {
                            (offset, try await readFully(file, offset: offset, length: length))
                        }
                    }
                    guard let chunk = try await group.next() else { break }
                    let (offset, buffer) = chunk
                    inFlight -= 1
                    try handle.seek(toOffset: offset)
                    try handle.write(contentsOf: Data(buffer.readableBytesView))
                    transfer.bytesDone += Int64(buffer.readableBytes)
                    if nextOffset >= size && inFlight == 0 { break }
                }
            }
            // Files that grew after we read their size (logs, etc.): read the rest sequentially.
            var tailOffset = size
            while true {
                try Task.checkCancellation()
                let buffer = try await file.read(from: tailOffset, length: UInt32(chunkSize))
                if buffer.readableBytes == 0 { break }
                try handle.seek(toOffset: tailOffset)
                try handle.write(contentsOf: Data(buffer.readableBytesView))
                tailOffset += UInt64(buffer.readableBytes)
                transfer.bytesDone += Int64(buffer.readableBytes)
            }
            try handle.close()
            try? await file.close()
            if FileManager.default.fileExists(atPath: localURL.path) {
                try FileManager.default.removeItem(at: localURL)
            }
            try FileManager.default.moveItem(at: partialURL, to: localURL)
        } catch {
            try? handle.close()
            try? await file.close()
            try? FileManager.default.removeItem(at: partialURL)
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

    private static func remoteSize(of path: String, sftp: SFTPClient) async throws -> Int64 {
        var total: Int64 = 0
        for entry in try await FileBrowserModel.list(path, sftp: sftp) {
            switch entry.kind {
            case .directory: total += try await remoteSize(of: entry.path, sftp: sftp)
            case .file: total += Int64(entry.size ?? 0)
            default: break
            }
        }
        return total
    }

    /// "file.txt", then "file 2.txt", "file 3.txt"… if the name is taken.
    private static func uniqueURL(in directory: URL, name: String) -> URL {
        var candidate = directory.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            counter += 1
        }
        return candidate
    }
}
