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

        var isFailure: Bool {
            switch self {
            case .failed, .completedWithErrors: return true
            default: return false
            }
        }
    }

    /// An item inside a folder transfer that could not be transferred.
    struct FailedItem: Identifiable, Hashable {
        var id: String { relativePath }
        /// Path relative to the transfer's root, e.g. "photos/2024/img.jpg". The root itself is "".
        let relativePath: String
        let message: String
    }

    let id = UUID()
    let direction: Direction
    /// Local file or folder (source for uploads, destination for downloads).
    let localURL: URL
    /// Remote file or folder (destination for uploads, source for downloads).
    let remotePath: String
    let isDirectory: Bool
    let connectionID: UUID
    let connectionName: String
    weak var session: SSHSession?

    @Published var state: State = .queued {
        didSet {
            // Lets list filters and badges that depend on state update.
            if oldValue != state { TransferQueue.shared.transferStateDidChange() }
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
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.isDirectory = isDirectory
        self.session = session
        self.connectionID = session.id
        self.connectionName = session.connection.displayName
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
        if state == .completedWithErrors {
            retryOnly = Set(failedItems.map(\.relativePath))
        } else {
            retryOnly = nil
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
