import Foundation

/// What to do when the destination of a file already exists.
enum ConflictAction: String, CaseIterable, Identifiable, Codable {
    case overwrite
    /// Continue from the size of the existing file (it is treated as a partial copy).
    case resume
    /// Keep both: the new copy gets a "name 2.ext" style name.
    case rename
    case skip

    var id: String { rawValue }

    var label: String {
        switch self {
        case .overwrite: return "Overwrite"
        case .resume: return "Resume"
        case .rename: return "Rename"
        case .skip: return "Skip"
        }
    }
}

/// Default answer for conflicts, set in Settings → Transfers.
enum ConflictPolicy: String, CaseIterable, Identifiable {
    case ask, overwrite, resume, rename, skip

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ask: return "Ask"
        case .overwrite: return "Overwrite"
        case .resume: return "Resume"
        case .rename: return "Rename (keep both)"
        case .skip: return "Skip"
        }
    }

    var action: ConflictAction? {
        switch self {
        case .ask: return nil
        case .overwrite: return .overwrite
        case .resume: return .resume
        case .rename: return .rename
        case .skip: return .skip
        }
    }
}

/// One upload or download in the queue. A transfer can be a single file or a folder tree.
@MainActor
final class Transfer: ObservableObject, Identifiable {
    enum Direction { case upload, download }

    enum State: Equatable {
        /// Waiting for a free slot (or for its connection to come back).
        case queued
        /// Listing folders to work out what to transfer.
        case preparing
        case running
        /// Paused on a "file already exists" question.
        case waitingForDecision
        /// Stopped by the user; Resume continues from where it stopped.
        case paused
        case completed
        /// Folder transfer finished, but some items failed. See `failedItems`.
        case completedWithErrors
        case cancelled
        case failed(String)

        var isActive: Bool {
            switch self {
            case .preparing, .running, .waitingForDecision: return true
            default: return false
            }
        }

        var isFinished: Bool {
            switch self {
            case .completed, .completedWithErrors, .cancelled, .failed: return true
            default: return false
            }
        }

        var canRetry: Bool {
            switch self {
            case .completedWithErrors, .cancelled, .failed: return true
            default: return false
            }
        }

        var canPause: Bool {
            self == .queued || isActive
        }

        var isFailure: Bool {
            switch self {
            case .failed, .completedWithErrors: return true
            default: return false
            }
        }
    }

    /// An item inside a folder transfer that could not be transferred.
    struct FailedItem: Identifiable, Hashable, Codable {
        var id: String { relativePath }
        /// Path relative to the transfer's root, e.g. "photos/2024/img.jpg". The root itself is "".
        let relativePath: String
        let message: String
    }

    let id: UUID
    let direction: Direction
    /// Local file or folder (source for uploads, destination for downloads).
    let localURL: URL
    /// Remote file or folder (destination for uploads, source for downloads).
    let remotePath: String
    let isDirectory: Bool
    let connectionID: UUID
    let connectionName: String

    /// The URL the sandbox granted access to: the source for uploads, the destination
    /// folder for downloads. Restored from `bookmark` after a relaunch.
    private(set) var accessScopeURL: URL?
    /// Security-scoped bookmark for `accessScopeURL`, so the transfer can still reach
    /// the file after the app restarts.
    private(set) var bookmark: Data?
    /// Set when a running or queued transfer was restored after the app quit or crashed.
    @Published var wasInterrupted = false
    /// Set when the bookmark could not be resolved after a relaunch.
    private(set) var accessError: String?

    /// The live session for this transfer's connection, if it is open.
    var session: SSHSession? {
        TransferQueue.shared.session(for: connectionID)
    }

    @Published var state: State = .queued {
        didSet {
            // Lets list filters and badges that depend on state update.
            if oldValue != state && !restoring { TransferQueue.shared.transferStateDidChange() }
        }
    }
    @Published var bytesTotal: Int64 = 0
    @Published var bytesDone: Int64 = 0
    @Published var filesTotal = 0
    @Published var filesDone = 0
    @Published var filesSkipped = 0
    @Published var currentItem = ""
    @Published var failedItems: [FailedItem] = []
    @Published private(set) var attempt = 0

    /// "Apply to all" answer for conflicts in this transfer.
    var conflictDecision: ConflictAction?
    /// When retrying a folder that completed with errors, only these items are redone.
    var retryOnly: Set<String>?
    var task: Task<Void, Never>?
    /// Set when the user pauses a running transfer, so stopping it ends as paused, not cancelled.
    var pauseRequested = false
    fileprivate var restoring = false

    // Speed is measured over the bytes actually sent in the current run.
    private var runStartedAt = Date()
    private var bytesAtRunStart: Int64 = 0
    var bytesSkippedThisRun: Int64 = 0

    init(
        direction: Direction,
        localURL: URL,
        remotePath: String,
        isDirectory: Bool,
        session: SSHSession
    ) {
        self.id = UUID()
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.isDirectory = isDirectory
        self.connectionID = session.id
        self.connectionName = session.connection.displayName

        // While the user's choice (open panel, drop) is fresh we have access; keep a
        // bookmark so the transfer can be resumed after a relaunch.
        let scope = direction == .upload ? localURL : localURL.deletingLastPathComponent()
        self.accessScopeURL = scope
        self.bookmark = try? scope.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Used when restoring a saved transfer.
    fileprivate init(
        id: UUID,
        direction: Direction,
        localURL: URL,
        remotePath: String,
        isDirectory: Bool,
        connectionID: UUID,
        connectionName: String,
        accessScopeURL: URL?,
        bookmark: Data?
    ) {
        self.id = id
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.isDirectory = isDirectory
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.accessScopeURL = accessScopeURL
        self.bookmark = bookmark
    }

    var name: String {
        direction == .upload ? localURL.lastPathComponent : RemotePath.lastComponent(of: remotePath)
    }

    var sourceDescription: String {
        direction == .upload ? localURL.path : "\(connectionName):\(remotePath)"
    }

    var destinationDescription: String {
        direction == .upload ? "\(connectionName):\(remotePath)" : localURL.path
    }

    var fraction: Double {
        guard bytesTotal > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(bytesDone) / Double(bytesTotal))
    }

    var bytesPerSecond: Double? {
        let elapsed = Date().timeIntervalSince(runStartedAt)
        let sent = bytesDone - bytesAtRunStart - bytesSkippedThisRun
        guard elapsed > 0.5, sent > 0 else { return nil }
        return Double(sent) / elapsed
    }

    /// Called by the queue each time the transfer (re)starts.
    func beginRun() {
        attempt += 1
        wasInterrupted = false
        pauseRequested = false
        state = .preparing
        bytesTotal = 0
        bytesDone = 0
        filesTotal = 0
        filesDone = 0
        filesSkipped = 0
        currentItem = ""
        failedItems = []
        runStartedAt = Date()
        bytesAtRunStart = 0
        bytesSkippedThisRun = 0
    }

    /// Bytes that did not need sending (skipped files, resumed portions).
    func addSkippedBytes(_ count: Int64) {
        bytesDone += count
        bytesSkippedThisRun += count
    }

    /// Prepares a finished transfer to run again. After a partial failure only the
    /// failed items are redone; files already present are resumed rather than re-sent.
    func prepareForRetry() {
        // After a partial failure only the failed items are redone. Otherwise keep any
        // earlier subset, e.g. a retry of failed items that was itself paused or stopped.
        if state == .completedWithErrors {
            retryOnly = Set(failedItems.map(\.relativePath))
        }
        // Retrying continues where it stopped. "Rename" would duplicate files that were
        // already copied on the first attempt, so it is replaced by resume as well.
        if conflictDecision == nil || conflictDecision == .rename {
            conflictDecision = .resume
        }
        state = .queued
        currentItem = ""
    }
}

// MARK: - Saving and restoring

extension Transfer {
    /// What is written to transfers.json.
    struct Record: Codable {
        enum SavedState: String, Codable {
            case queued, interrupted, paused, completed, completedWithErrors, cancelled, failed
        }

        var id: UUID
        var upload: Bool
        var localPath: String
        var remotePath: String
        var isDirectory: Bool
        var connectionID: UUID
        var connectionName: String
        var bookmark: Data?
        var state: SavedState
        var message: String?
        var bytesTotal: Int64
        var bytesDone: Int64
        var filesTotal: Int
        var filesDone: Int
        var filesSkipped: Int
        var failedItems: [FailedItem]
        var conflictDecision: ConflictAction?
        var retryOnly: [String]?
    }

    var record: Record {
        let saved: Record.SavedState
        var message: String?
        switch state {
        case .queued: saved = .queued
        case .paused: saved = .paused
        case .preparing, .running, .waitingForDecision: saved = .interrupted
        case .completed: saved = .completed
        case .completedWithErrors: saved = .completedWithErrors
        case .cancelled: saved = .cancelled
        case .failed(let text):
            saved = .failed
            message = text
        }
        return Record(
            id: id,
            upload: direction == .upload,
            localPath: localURL.path,
            remotePath: remotePath,
            isDirectory: isDirectory,
            connectionID: connectionID,
            connectionName: connectionName,
            bookmark: bookmark,
            state: wasInterrupted && saved == .queued ? .interrupted : saved,
            message: message,
            bytesTotal: bytesTotal,
            bytesDone: bytesDone,
            filesTotal: filesTotal,
            filesDone: filesDone,
            filesSkipped: filesSkipped,
            failedItems: failedItems,
            conflictDecision: conflictDecision,
            retryOnly: retryOnly.map { Array($0) }
        )
    }

    /// Restores a saved transfer. Transfers that were running or waiting when the app
    /// stopped come back queued, set to resume, and start when their connection is up.
    convenience init(record: Record) {
        var accessScope: URL?
        var bookmark = record.bookmark
        var accessError: String?
        let savedLocal = URL(fileURLWithPath: record.localPath)

        if let data = record.bookmark {
            var stale = false
            do {
                let resolved = try URL(
                    resolvingBookmarkData: data,
                    options: [.withSecurityScope],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                accessScope = resolved
                if stale, resolved.startAccessingSecurityScopedResource() {
                    bookmark = try? resolved.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                    resolved.stopAccessingSecurityScopedResource()
                }
            } catch {
                accessError = "Lost access to \(record.upload ? savedLocal.path : savedLocal.deletingLastPathComponent().path). Start the transfer again from the file browser."
            }
        }

        // The file or folder may have been moved; follow the bookmark.
        let localURL: URL
        if let accessScope {
            localURL = record.upload ? accessScope : accessScope.appendingPathComponent(savedLocal.lastPathComponent)
        } else {
            localURL = savedLocal
        }

        self.init(
            id: record.id,
            direction: record.upload ? .upload : .download,
            localURL: localURL,
            remotePath: record.remotePath,
            isDirectory: record.isDirectory,
            connectionID: record.connectionID,
            connectionName: record.connectionName,
            accessScopeURL: accessScope,
            bookmark: bookmark
        )
        self.accessError = accessError
        bytesTotal = record.bytesTotal
        bytesDone = record.bytesDone
        filesTotal = record.filesTotal
        filesDone = record.filesDone
        filesSkipped = record.filesSkipped
        failedItems = record.failedItems
        conflictDecision = record.conflictDecision
        retryOnly = record.retryOnly.map(Set.init)

        switch record.state {
        case .queued, .interrupted:
            if let accessError {
                setRestoredState(.failed(accessError))
            } else {
                if record.state == .interrupted {
                    wasInterrupted = true
                    // Continue from what is already on disk / on the server.
                    if conflictDecision == nil || conflictDecision == .rename {
                        conflictDecision = .resume
                    }
                }
                setRestoredState(.queued)
            }
        case .paused:
            setRestoredState(accessError.map { .failed($0) } ?? .paused)
        case .completed: setRestoredState(.completed)
        case .completedWithErrors: setRestoredState(.completedWithErrors)
        case .cancelled: setRestoredState(.cancelled)
        case .failed: setRestoredState(.failed(record.message ?? "Failed."))
        }
    }

    private func setRestoredState(_ restored: State) {
        // Assigning during restore must not call back into the queue that is loading us.
        restoring = true
        state = restored
        restoring = false
    }
}
