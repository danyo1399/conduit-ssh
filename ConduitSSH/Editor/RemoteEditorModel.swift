import Foundation
import NIOCore
import Citadel

/// One remote file open in the text editor. The file is downloaded into memory
/// when the editor opens and written back over SFTP when the user saves.
@MainActor
final class RemoteEditorModel: ObservableObject {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    /// Bigger files are refused: they are rarely hand-edited text, and NSTextView
    /// slows down well before this.
    nonisolated static let maxSize: UInt64 = 10 * 1024 * 1024
    nonisolated private static let chunkSize = TransferEngine.chunkSize
    nonisolated private static let window = TransferEngine.window

    let connectionID: UUID
    let remotePath: String
    let name: String
    /// "Connection name" shown in the window subtitle.
    let connectionName: String
    private weak var session: SSHSession?

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var isSaving = false
    @Published private(set) var isDirty = false {
        didSet { if isDirty != oldValue { onDirtyChange?(isDirty) } }
    }
    /// Lets the window show the unsaved-changes dot in its close button.
    var onDirtyChange: (@MainActor (Bool) -> Void)?
    @Published private(set) var lastSaved: Date?
    @Published private(set) var encodingName = "UTF-8"
    @Published var saveError: String?
    /// Set when the file changed on the server since it was opened; the view asks
    /// whether to overwrite it.
    @Published var remoteChangeDetected = false

    /// The text being edited. Not @Published so typing does not re-render SwiftUI;
    /// the text view owns the live copy and reports changes through `textDidChange`.
    private(set) var text = ""
    /// Bumped whenever `text` is replaced from outside the text view (load, reload).
    @Published private(set) var contentVersion = 0
    /// Bumped on every edit, so a save only clears `isDirty` if nothing was typed meanwhile.
    private var editCount = 0
    private var encoding: String.Encoding = .utf8
    /// Size and modification time on the server when the file was last read or written.
    private var remoteStamp: RemoteStamp?

    init(file: RemoteFile, session: SSHSession) {
        self.connectionID = session.id
        self.remotePath = file.path
        self.name = file.name
        self.connectionName = session.connection.displayName
        self.session = session
    }

    // MARK: Editing

    func textDidChange(_ newText: String) {
        text = newText
        editCount += 1
        if !isDirty { isDirty = true }
    }

    // MARK: Load

    /// Downloads the file, replacing whatever is in the editor.
    func load() async {
        phase = .loading
        saveError = nil
        remoteChangeDetected = false
        do {
            let sftp = try await sftpClient()
            let (data, stamp) = try await Self.read(remotePath, sftp: sftp)
            let (decoded, encoding) = try Self.decode(data, name: name)
            text = decoded
            self.encoding = encoding
            encodingName = Self.label(for: encoding)
            remoteStamp = stamp
            isDirty = false
            editCount = 0
            contentVersion += 1
            phase = .ready
        } catch {
            phase = .failed(ErrorDescription.describe(error))
        }
    }

    // MARK: Save

    /// Uploads the editor's text over the remote file. Returns true when the file
    /// was written. Unless `overwritingRemoteChanges`, it first checks that nobody
    /// changed the file on the server since it was opened.
    @discardableResult
    func save(overwritingRemoteChanges: Bool = false) async -> Bool {
        guard phase == .ready, !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        remoteChangeDetected = false

        let snapshot = text
        let snapshotEdit = editCount
        do {
            let sftp = try await sftpClient()
            if !overwritingRemoteChanges, let remoteStamp {
                // A missing file also counts as a change (deleted or renamed meanwhile).
                let current = try? await RemoteStamp(sftp.getAttributes(at: remotePath))
                if current != remoteStamp {
                    remoteChangeDetected = true
                    return false
                }
            }

            var data = snapshot.data(using: encoding)
            if data == nil {
                // Text typed that the original encoding (Latin-1) cannot hold.
                encoding = .utf8
                encodingName = Self.label(for: .utf8)
                data = Data(snapshot.utf8)
            }
            try await Self.write(data ?? Data(), to: remotePath, sftp: sftp)

            remoteStamp = try? await RemoteStamp(sftp.getAttributes(at: remotePath))
            if editCount == snapshotEdit { isDirty = false }
            lastSaved = Date()
            saveError = nil
            session?.fileBrowser.transferDidFinish(remotePath: remotePath)
            return true
        } catch {
            saveError = "Could not save: \(ErrorDescription.describe(error))"
            return false
        }
    }

    // MARK: SFTP

    private func sftpClient() async throws -> SFTPClient {
        guard let session, session.state == .connected else {
            throw SessionError("Not connected to \(connectionName). Reconnect and try again; your changes are kept here.")
        }
        return try await session.fileBrowser.sftpClient()
    }

    nonisolated private static func read(_ path: String, sftp: SFTPClient) async throws -> (Data, RemoteStamp) {
        // stat follows symlinks. Check the type before opening: opening a FIFO would hang.
        let attributes = try await sftp.getAttributes(at: path)
        if let permissions = attributes.permissions {
            switch permissions & 0o170000 {
            case 0o100000: break
            case 0o040000: throw SessionError("\"\(RemotePath.lastComponent(of: path))\" is a folder.")
            default: throw SessionError("\"\(RemotePath.lastComponent(of: path))\" is not a regular file.")
            }
        }
        let size = attributes.size ?? 0
        if size > maxSize { throw tooLarge(size) }

        let file = try await sftp.openFile(filePath: path, flags: .read)
        do {
            // Read the expected size in parallel chunks, then join the run of chunks that
            // starts at 0 and continue sequentially from where it ends. That covers short
            // reads and files that grew since the stat.
            var chunks: [UInt64: ByteBuffer] = [:]
            try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
                var next: UInt64 = 0
                var inFlight = 0
                while true {
                    while next < size && inFlight < window {
                        let offset = next
                        let length = UInt32(min(UInt64(chunkSize), size - offset))
                        next += UInt64(length)
                        inFlight += 1
                        group.addTask { (offset, try await file.read(from: offset, length: length)) }
                    }
                    guard let chunk = try await group.next() else { break }
                    inFlight -= 1
                    chunks[chunk.0] = chunk.1
                    if next >= size && inFlight == 0 { break }
                }
            }

            var data = Data()
            data.reserveCapacity(Int(size))
            for offset in chunks.keys.sorted() {
                guard offset == UInt64(data.count), let buffer = chunks[offset] else { break }
                data.append(contentsOf: buffer.readableBytesView)
            }
            while true {
                let buffer = try await file.read(from: UInt64(data.count), length: UInt32(chunkSize))
                if buffer.readableBytes == 0 { break }
                data.append(contentsOf: buffer.readableBytesView)
                if UInt64(data.count) > maxSize { throw tooLarge(UInt64(data.count)) }
            }
            try? await file.close()
            return (data, RemoteStamp(attributes))
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// Writes in place (truncate, then write), which keeps the file's owner, group,
    /// permissions and hard links. If the connection drops mid-write the file can be
    /// left short, but the editor still has the full text and saving again fixes it.
    nonisolated private static func write(_ data: Data, to path: String, sftp: SFTPClient) async throws {
        let file = try await sftp.openFile(filePath: path, flags: [.write, .create, .truncate])
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var offset = 0
                var inFlight = 0
                while offset < data.count {
                    if inFlight >= window {
                        _ = try await group.next()
                        inFlight -= 1
                    }
                    let end = min(offset + chunkSize, data.count)
                    let chunk = ByteBuffer(bytes: data[data.startIndex + offset ..< data.startIndex + end])
                    let at = UInt64(offset)
                    group.addTask { try await file.write(chunk, at: at) }
                    inFlight += 1
                    offset = end
                }
                try await group.waitForAll()
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    // MARK: Text encoding

    nonisolated private static func decode(_ data: Data, name: String) throws -> (String, String.Encoding) {
        if data.contains(0) {
            throw SessionError("\"\(name)\" looks like a binary file, so it cannot be edited as text.")
        }
        if let text = String(data: data, encoding: .utf8) {
            return (text, .utf8)
        }
        // Not UTF-8. Latin-1 maps every byte, so the file round-trips unchanged.
        if let text = String(data: data, encoding: .isoLatin1) {
            return (text, .isoLatin1)
        }
        throw SessionError("\"\(name)\" is not in a text encoding Conduit SSH can read.")
    }

    nonisolated private static func label(for encoding: String.Encoding) -> String {
        encoding == .isoLatin1 ? "ISO Latin 1" : "UTF-8"
    }

    nonisolated private static func tooLarge(_ size: UInt64) -> SessionError {
        let formatter = ByteCountFormatter()
        let limit = formatter.string(fromByteCount: Int64(maxSize))
        let actual = formatter.string(fromByteCount: Int64(clamping: size))
        return SessionError("This file is \(actual), over the \(limit) limit for editing. Download it instead.")
    }
}

/// What the server reported about a file, to notice changes made by someone else.
private struct RemoteStamp: Equatable {
    let size: UInt64?
    let modified: Date?

    init(_ attributes: SFTPFileAttributes) {
        size = attributes.size
        modified = attributes.accessModificationTime?.modificationTime
    }
}
