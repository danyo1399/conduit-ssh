import AppKit
import Foundation

/// A "file already exists" question waiting for the user.
struct ConflictRequest: Identifiable {
    let id = UUID()
    let transferID: UUID
    let transferName: String
    let direction: Transfer.Direction
    let itemName: String
    /// Where the existing file is, for display.
    let destinationDescription: String
    let existingSize: UInt64?
    let existingModified: Date?
    let incomingSize: UInt64?
    let incomingModified: Date?
    fileprivate let continuation: CheckedContinuation<(ConflictAction, Bool)?, Never>

    /// Resume only makes sense when the existing file is a shorter copy.
    var canResume: Bool {
        guard let existingSize, let incomingSize else { return false }
        return existingSize < incomingSize
    }
}

/// App-wide transfer queue shared by all connections, like Cyberduck's Transfers window.
@MainActor
final class TransferQueue: ObservableObject {
    static let shared = TransferQueue()

    enum Keys {
        static let maxConcurrent = "transfers.maxConcurrent"
        static let uploadConflict = "transfers.uploadConflict"
        static let downloadConflict = "transfers.downloadConflict"
    }

    /// In queue order: queued transfers start from the top.
    @Published private(set) var transfers: [Transfer] = []
    /// The conflict question currently shown; others wait behind it.
    @Published private(set) var activeConflict: ConflictRequest?
    private var pendingConflicts: [ConflictRequest] = []

    @Published var maxConcurrent: Int {
        didSet {
            maxConcurrent = min(max(maxConcurrent, 1), 10)
            UserDefaults.standard.set(maxConcurrent, forKey: Keys.maxConcurrent)
            schedule()
        }
    }

    private weak var sessionManager: SessionManager?
    private weak var store: ConnectionStore?
    private let fileName = "transfers.json"
    private var saveScheduled = false

    private init() {
        let saved = UserDefaults.standard.integer(forKey: Keys.maxConcurrent)
        maxConcurrent = saved > 0 ? min(saved, 10) : 3

        // Restore the queue from the last run (normal quit or crash).
        let records = AppStorageLocation.load([Transfer.Record].self, from: fileName) ?? []
        transfers = records.map(Transfer.init(record:))

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                TransferQueue.shared.saveNow()
            }
        }
    }

    /// Connects the queue to the app's sessions and saved connections. Restored
    /// transfers start once their connection is open.
    func attach(sessions: SessionManager, store: ConnectionStore) {
        self.sessionManager = sessions
        self.store = store
        schedule()
    }

    func session(for connectionID: UUID) -> SSHSession? {
        sessionManager?.existingSession(for: connectionID)
    }

    // MARK: Saving

    /// Saves soon, batching bursts of changes. The file is written atomically, so a
    /// crash leaves either the old or the new version.
    func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.saveNow()
        }
    }

    func saveNow() {
        saveScheduled = false
        AppStorageLocation.save(transfers.map(\.record), to: fileName)
    }

    // MARK: Adding

    func enqueueUploads(_ urls: [URL], to remoteDirectory: String, session: SSHSession) {
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let transfer = Transfer(
                direction: .upload,
                localURL: url,
                remotePath: RemotePath.join(remoteDirectory, url.lastPathComponent),
                isDirectory: isDirectory,
                session: session
            )
            transfers.append(transfer)
        }
        schedule()
        scheduleSave()
    }

    @discardableResult
    func enqueueDownloads(_ files: [RemoteFile], to localDirectory: URL, session: SSHSession) -> [Transfer] {
        var added: [Transfer] = []
        for file in files where file.kind == .file || file.kind == .directory || file.kind == .symlink {
            let transfer = Transfer(
                direction: .download,
                localURL: localDirectory.appendingPathComponent(file.name),
                remotePath: file.path,
                isDirectory: file.isDirectory,
                session: session
            )
            transfers.append(transfer)
            added.append(transfer)
        }
        schedule()
        scheduleSave()
        return added
    }

    // MARK: Counts

    var activeCount: Int {
        transfers.filter { $0.state.isActive || $0.state == .queued }.count
    }

    var failedCount: Int {
        transfers.filter { $0.state.isFailure }.count
    }

    func transfers(for connectionID: UUID) -> [Transfer] {
        transfers.filter { $0.connectionID == connectionID }
    }

    // MARK: Scheduling

    /// Starts queued transfers while there are free slots. Transfers whose connection is
    /// down stay queued and start once it reconnects.
    func schedule() {
        var free = maxConcurrent - transfers.filter { $0.state.isActive }.count
        for transfer in transfers where free > 0 && transfer.state == .queued {
            if let store, store.connection(id: transfer.connectionID) == nil {
                transfer.state = .failed("The connection \"\(transfer.connectionName)\" was deleted.")
                continue
            }
            // Not open yet (e.g. right after launch): wait until the user connects.
            guard let session = transfer.session, session.state == .connected else { continue }
            free -= 1
            start(transfer)
        }
        updateDockBadge()
    }

    private func start(_ transfer: Transfer) {
        transfer.beginRun()
        transfer.task = Task {
            await TransferEngine.run(transfer, queue: self)
            transfer.task = nil
            if transfer.state.isFinished, transfer.direction == .upload {
                transfer.session?.fileBrowser.transferDidFinish(remotePath: transfer.remotePath)
            }
            self.schedule()
        }
    }

    // MARK: Controls

    /// Stops a queued or running transfer, keeping what was copied so far.
    func pause(_ transfer: Transfer) {
        if transfer.state == .queued {
            transfer.state = .paused
        } else if transfer.state.isActive {
            transfer.pauseRequested = true
            transfer.task?.cancel()
            answerConflicts(for: transfer.id, with: nil)
        }
        schedule()
    }

    /// Puts a paused transfer back in the queue; it continues from where it stopped.
    func resume(_ transfer: Transfer) {
        guard transfer.state == .paused else { return }
        transfer.prepareForRetry()
        schedule()
    }

    func pauseAll(connectionID: UUID? = nil) {
        for transfer in transfers where (connectionID == nil || transfer.connectionID == connectionID) && transfer.state.canPause {
            pause(transfer)
        }
    }

    func resumeAll(connectionID: UUID? = nil) {
        for transfer in transfers where (connectionID == nil || transfer.connectionID == connectionID) && transfer.state == .paused {
            transfer.prepareForRetry()
        }
        schedule()
    }

    func cancel(_ transfer: Transfer) {
        if transfer.state == .queued || transfer.state == .paused {
            transfer.state = .cancelled
        } else if transfer.state.isActive {
            transfer.task?.cancel()
            answerConflicts(for: transfer.id, with: nil)
        }
        schedule()
    }

    func cancelAll(connectionID: UUID? = nil) {
        for transfer in transfers where connectionID == nil || transfer.connectionID == connectionID {
            if transfer.state == .queued || transfer.state.isActive {
                cancel(transfer)
            }
        }
    }

    func retry(_ transfer: Transfer) {
        guard transfer.state.canRetry else { return }
        transfer.prepareForRetry()
        schedule()
    }

    func retryAllFailed() {
        for transfer in transfers where transfer.state.canRetry && transfer.state != .cancelled {
            transfer.prepareForRetry()
        }
        schedule()
    }

    func remove(_ transfer: Transfer) {
        guard !transfer.state.isActive else { return }
        transfers.removeAll { $0.id == transfer.id }
        updateDockBadge()
        scheduleSave()
    }

    func clearFinished() {
        transfers.removeAll { $0.state == .completed }
        updateDockBadge()
        scheduleSave()
    }

    func clearAllFinished() {
        transfers.removeAll { $0.state.isFinished }
        updateDockBadge()
        scheduleSave()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        transfers.move(fromOffsets: source, toOffset: destination)
        scheduleSave()
    }

    func moveToTop(_ transfer: Transfer) {
        guard let index = transfers.firstIndex(where: { $0.id == transfer.id }) else { return }
        let item = transfers.remove(at: index)
        transfers.insert(item, at: 0)
        scheduleSave()
    }

    /// Called when a connection drops or is closed. Running transfers stop; queued
    /// ones wait for the connection to return.
    func connectionDidClose(_ connectionID: UUID, userInitiated: Bool) {
        if userInitiated {
            cancelAll(connectionID: connectionID)
        } else {
            for transfer in transfers where transfer.connectionID == connectionID && transfer.state.isActive {
                transfer.task?.cancel()
                answerConflicts(for: transfer.id, with: nil)
                transfer.state = .failed("Connection lost.")
            }
        }
        updateDockBadge()
    }

    // MARK: Conflicts

    /// Default answer from Settings, or nil to ask.
    func defaultConflictAction(for direction: Transfer.Direction) -> ConflictAction? {
        let key = direction == .upload ? Keys.uploadConflict : Keys.downloadConflict
        let policy = ConflictPolicy(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .ask
        return policy.action
    }

    /// Shows the question and waits. Returns nil if the transfer should stop.
    func ask(
        transfer: Transfer,
        itemName: String,
        destinationDescription: String,
        existingSize: UInt64?,
        existingModified: Date?,
        incomingSize: UInt64?,
        incomingModified: Date?
    ) async -> (ConflictAction, applyToAll: Bool)? {
        let previousState = transfer.state
        transfer.state = .waitingForDecision
        let answer = await withCheckedContinuation { continuation in
            let request = ConflictRequest(
                transferID: transfer.id,
                transferName: transfer.name,
                direction: transfer.direction,
                itemName: itemName,
                destinationDescription: destinationDescription,
                existingSize: existingSize,
                existingModified: existingModified,
                incomingSize: incomingSize,
                incomingModified: incomingModified,
                continuation: continuation
            )
            pendingConflicts.append(request)
            if activeConflict == nil { showNextConflict() }
        }
        if transfer.state == .waitingForDecision {
            transfer.state = previousState
        }
        return answer.map { ($0.0, applyToAll: $0.1) }
    }

    /// Answer from the conflict sheet. `action` nil cancels the transfer.
    func answer(_ request: ConflictRequest, action: ConflictAction?, applyToAll: Bool) {
        pendingConflicts.removeAll { $0.id == request.id }
        if activeConflict?.id == request.id { activeConflict = nil }
        if let action {
            request.continuation.resume(returning: (action, applyToAll))
            if applyToAll {
                // Answer the transfer's other waiting questions the same way.
                for other in pendingConflicts where other.transferID == request.transferID {
                    other.continuation.resume(returning: (action, true))
                }
                pendingConflicts.removeAll { $0.transferID == request.transferID }
            }
        } else {
            request.continuation.resume(returning: nil)
            if let transfer = transfers.first(where: { $0.id == request.transferID }) {
                transfer.task?.cancel()
            }
            answerConflicts(for: request.transferID, with: nil)
        }
        showNextConflict()
    }

    private func answerConflicts(for transferID: UUID, with action: ConflictAction?) {
        let matching = pendingConflicts.filter { $0.transferID == transferID }
        pendingConflicts.removeAll { $0.transferID == transferID }
        for request in matching {
            request.continuation.resume(returning: action.map { ($0, false) })
        }
        if let active = activeConflict, active.transferID == transferID {
            activeConflict = nil
        }
        showNextConflict()
    }

    private func showNextConflict() {
        guard activeConflict == nil else { return }
        activeConflict = pendingConflicts.first
    }

    func transferStateDidChange() {
        objectWillChange.send()
        updateDockBadge()
        scheduleSave()
    }

    // MARK: Dock

    private func updateDockBadge() {
        let count = activeCount
        NSApp?.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }
}
