import AppKit
import Combine
import UniformTypeIdentifiers

/// What a dragged row carries: the remote file and the browser it came from.
final class PromisedRemoteFile {
    let file: RemoteFile
    weak var model: FileBrowserModel?

    init(file: RemoteFile, model: FileBrowserModel) {
        self.file = file
        self.model = model
    }
}

/// Makes file promises for rows dragged out of the file browser and hands the drops
/// to `DragOutDownloads`.
final class RemoteFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    static let shared = RemoteFilePromiseDelegate()

    static func provider(for file: RemoteFile, model: FileBrowserModel) -> NSFilePromiseProvider {
        let type: UTType
        if file.isDirectory {
            type = .folder
        } else {
            type = UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
        }
        // The provider holds its delegate weakly; `shared` lives for the whole app.
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: shared)
        provider.userInfo = PromisedRemoteFile(file: file, model: model)
        return provider
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider.userInfo as? PromisedRemoteFile)?.file.name ?? "Download"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        .main
    }

    /// Called once per dropped item. `url` is where the receiver wants the item
    /// (for Finder: the drop folder plus the file's name).
    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let promised = filePromiseProvider.userInfo as? PromisedRemoteFile else {
            completionHandler(CocoaError(.fileWriteUnknown))
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let model = promised.model else {
                    completionHandler(CocoaError(.fileWriteUnknown))
                    return
                }
                DragOutDownloads.shared.receive(promised.file, from: model, promisedURL: url, completion: completionHandler)
            }
        }
    }
}

/// Turns rows dropped on a Finder folder into downloads in the transfer queue.
///
/// - Drops arrive one item at a time; items that land in the same folder within a moment
///   are queued together.
/// - The app is sandboxed. A drop lets it write to the drop folder only while the
///   promise is open, so a security-scoped bookmark of the folder is made straight away
///   and kept open for the rest of the run (the transfer also bookmarks it, for resuming
///   after a relaunch). If the folder still can't be written, the user is asked to pick
///   it in an open panel, which grants access.
/// - Finder is told the drop is done as soon as the download is queued; the file then
///   appears when the transfer finishes, like Cyberduck. Apps that read the file straight
///   away (Mail, Messages, ...) receive promises in a temporary folder; for those the
///   promise stays open until the transfer ends, so they get the finished file.
@MainActor
final class DragOutDownloads {
    static let shared = DragOutDownloads()

    private struct Item {
        let file: RemoteFile
        let model: FileBrowserModel
        let completion: (Error?) -> Void
    }

    private enum Outcome {
        case pending
        case done(Error?)
    }

    /// Dropped items waiting to be queued, by destination folder.
    private var pending: [URL: [Item]] = [:]
    private var flushWork: DispatchWorkItem?
    /// Folders whose security scope this run keeps open.
    private var openScopes: Set<String> = []
    /// Promises held open until their transfer ends.
    private var watchers: [UUID: AnyCancellable] = [:]

    private init() {}

    func receive(_ file: RemoteFile, from model: FileBrowserModel, promisedURL: URL, completion: @escaping (Error?) -> Void) {
        let folder = promisedURL.deletingLastPathComponent().standardizedFileURL
        // Must happen while the promise is open: that is when the sandbox lets us in.
        keepAccess(to: folder)
        pending[folder, default: []].append(Item(file: file, model: model, completion: completion))

        flushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func flush() {
        flushWork = nil
        let batches = pending
        pending = [:]
        for (folder, items) in batches {
            if Self.canWrite(to: folder) {
                enqueue(items, to: folder, holdPromises: Self.isTemporaryLocation(folder))
            } else {
                askForAccess(items, suggesting: folder)
            }
        }
    }

    private func enqueue(_ items: [Item], to folder: URL, holdPromises: Bool) {
        let byBrowser = Dictionary(grouping: items) { ObjectIdentifier($0.model) }
        for group in byBrowser.values {
            let transfers = group[0].model.queueDownloads(group.map(\.file), to: folder)
            for item in group {
                if holdPromises, let transfer = transfers.first(where: { $0.remotePath == item.file.path }) {
                    complete(item.completion, when: transfer)
                } else {
                    item.completion(nil)
                }
            }
        }
    }

    /// Fallback when the drop didn't give us access to the folder.
    private func askForAccess(_ items: [Item], suggesting folder: URL) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "Download Here"
        let what = items.count == 1 ? "\"\(items[0].file.name)\"" : "\(items.count) items"
        panel.message = "Conduit SSH needs permission to save into \"\(folder.lastPathComponent)\". Choose the folder to download \(what) into."
        guard panel.runModal() == .OK, let chosen = panel.url else {
            items.forEach { $0.completion(CocoaError(.userCancelled)) }
            return
        }
        let sameFolder = chosen.standardizedFileURL == folder
        enqueue(items, to: chosen, holdPromises: sameFolder && Self.isTemporaryLocation(folder))
    }

    /// Calls `completion` once the transfer has finished, failed or been cancelled.
    private func complete(_ completion: @escaping (Error?) -> Void, when transfer: Transfer) {
        let id = UUID()
        var finished = false
        let watcher = transfer.$state.sink { [weak self] state in
            guard !finished, case .done(let error) = Self.outcome(of: state) else { return }
            finished = true
            completion(error)
            self?.watchers[id] = nil
        }
        if !finished { watchers[id] = watcher }
    }

    private static func outcome(of state: Transfer.State) -> Outcome {
        switch state {
        case .queued, .preparing, .running, .waitingForDecision, .paused:
            return .pending
        case .completed, .completedWithErrors:
            return .done(nil)
        case .cancelled:
            return .done(CocoaError(.userCancelled))
        case .failed(let message):
            return .done(NSError(domain: "ConduitSSH.Transfer", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
        }
    }

    // MARK: Sandbox access

    private func keepAccess(to folder: URL) {
        guard !openScopes.contains(folder.path) else { return }
        guard let bookmark = try? folder.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else { return }
        var stale = false
        guard let scoped = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ), scoped.startAccessingSecurityScopedResource() else { return }
        // Left open on purpose: queued downloads may start much later in this run.
        openScopes.insert(folder.path)
    }

    /// Whether the app can create files in `folder` (downloads are written to
    /// "<name>.download" next to the final file, then renamed).
    private static func canWrite(to folder: URL) -> Bool {
        let probe = folder.appendingPathComponent(".conduit-ssh-write-check-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else { return false }
        try? FileManager.default.removeItem(at: probe)
        return true
    }

    /// A receiver's scratch folder rather than a folder the user dropped onto.
    private static func isTemporaryLocation(_ folder: URL) -> Bool {
        let path = folder.resolvingSymlinksInPath().path + "/"
        let prefixes = ["/private/var/folders/", "/var/folders/", "/private/tmp/", "/tmp/"]
        let parts = ["/Library/Containers/", "/Library/Group Containers/", "/Library/Caches/"]
        return prefixes.contains { path.hasPrefix($0) } || parts.contains { path.contains($0) }
    }
}
