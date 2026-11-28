import SwiftUI

/// The transfer queue. With `connectionID` nil it shows every connection (the
/// Transfers window); otherwise only that connection (the panel under Files).
struct TransfersListView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case active = "Active"
        case failed = "Failed"
        case completed = "Completed"

        var id: String { rawValue }

        @MainActor
        func matches(_ transfer: Transfer) -> Bool {
            switch self {
            case .all: return true
            case .active: return transfer.state == .queued || transfer.state == .paused || transfer.state.isActive
            case .failed: return transfer.state.isFailure || transfer.state == .cancelled
            case .completed: return transfer.state == .completed
            }
        }
    }

    @ObservedObject var queue: TransferQueue
    var connectionID: UUID?
    var compact = false

    @State private var filter: Filter = .all
    @Environment(\.openWindow) private var openWindow

    private var scoped: [Transfer] {
        connectionID.map { queue.transfers(for: $0) } ?? queue.transfers
    }

    private var items: [Transfer] {
        scoped.filter { filter.matches($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if items.isEmpty {
                Text(scoped.isEmpty ? "No transfers" : "No \(filter.rawValue.lowercased()) transfers")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(items) { transfer in
                        TransferRow(transfer: transfer, queue: queue, showsConnection: connectionID == nil)
                    }
                    .onMove(perform: canReorder ? move : nil)
                }
                .listStyle(.inset)
            }
        }
    }

    /// Drag-to-reorder maps list positions to queue positions, so only the full list allows it.
    private var canReorder: Bool {
        connectionID == nil && filter == .all
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        queue.move(fromOffsets: source, toOffset: destination)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if compact {
                Text("Transfers").font(.headline)
            }
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { filter in
                    Text(label(for: filter)).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            if scoped.contains(where: { $0.state.canRetry && $0.state != .cancelled }) {
                Button("Retry Failed") {
                    for transfer in scoped where transfer.state.canRetry && transfer.state != .cancelled {
                        queue.retry(transfer)
                    }
                }
            }
            if scoped.contains(where: { $0.state.canPause }) {
                Button("Pause All") {
                    queue.pauseAll(connectionID: connectionID)
                }
            }
            if scoped.contains(where: { $0.state == .paused }) {
                Button("Resume All") {
                    queue.resumeAll(connectionID: connectionID)
                }
            }
            if scoped.contains(where: { $0.state == .queued || $0.state.isActive }) {
                Button("Cancel All") {
                    queue.cancelAll(connectionID: connectionID)
                }
            }
            Menu("Clear") {
                Button("Clear Completed") {
                    for transfer in scoped where transfer.state == .completed { queue.remove(transfer) }
                }
                Button("Clear All Finished") {
                    for transfer in scoped where transfer.state.isFinished { queue.remove(transfer) }
                }
            }
            .fixedSize()
            .disabled(!scoped.contains { $0.state.isFinished })

            if compact {
                Button {
                    openWindow(id: "transfers")
                } label: {
                    Image(systemName: "macwindow")
                }
                .buttonStyle(.borderless)
                .help("Open the Transfers window (⌥⌘T)")
            }
        }
        .controlSize(compact ? .small : .regular)
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 5 : 8)
    }

    private func label(for filter: Filter) -> String {
        let count = scoped.filter { filter.matches($0) }.count
        return filter == .all || count == 0 ? filter.rawValue : "\(filter.rawValue) (\(count))"
    }
}

/// The standalone Transfers window (⌥⌘T), covering all connections.
struct TransfersWindowView: View {
    @ObservedObject var queue: TransferQueue

    var body: some View {
        VStack(spacing: 0) {
            TransfersListView(queue: queue)
            Divider()
            HStack {
                Stepper(value: $queue.maxConcurrent, in: 1...10) {
                    Text("Up to \(queue.maxConcurrent) at a time")
                }
                .fixedSize()
                Spacer()
                Text(summary)
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(minWidth: 560, minHeight: 320)
    }

    private var summary: String {
        let active = queue.activeCount
        let failed = queue.failedCount
        var parts: [String] = []
        if active > 0 { parts.append("\(active) in progress or queued") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "\(queue.transfers.count) transfers" : parts.joined(separator: " · ")
    }
}

private struct TransferRow: View {
    @ObservedObject var transfer: Transfer
    let queue: TransferQueue
    let showsConnection: Bool

    @State private var showFailures = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            statusIcon
                .font(.title2)
                .frame(width: 26)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: transfer.direction == .upload ? "arrow.up" : "arrow.down")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Text(transfer.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if transfer.isDirectory {
                        Image(systemName: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if showsConnection {
                        Text(transfer.connectionName)
                            .font(.caption)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(.quaternary))
                    }
                    Spacer()
                    Text(sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                if transfer.state == .running || transfer.state == .preparing || transfer.state == .paused {
                    ProgressView(value: transfer.state == .preparing ? nil : transfer.fraction)
                        .progressViewStyle(.linear)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                if transfer.state == .completedWithErrors, !transfer.failedItems.isEmpty {
                    DisclosureGroup(isExpanded: $showFailures) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(transfer.failedItems.prefix(200)) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.red)
                                        .font(.caption2)
                                    Text(item.relativePath.isEmpty ? transfer.name : item.relativePath)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(item.message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .textSelection(.enabled)
                            }
                            if transfer.failedItems.count > 200 {
                                Text("…and \(transfer.failedItems.count - 200) more")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 2)
                    } label: {
                        Text("Show \(transfer.failedItems.count) failed item\(transfer.failedItems.count == 1 ? "" : "s")")
                            .font(.caption)
                    }
                }
            }

            actionButtons
                .padding(.top, 2)
        }
        .padding(.vertical, 4)
        .contextMenu { menu }
    }

    // MARK: Pieces

    @ViewBuilder
    private var statusIcon: some View {
        switch transfer.state {
        case .queued:
            Image(systemName: transfer.wasInterrupted ? "pause.circle" : "clock")
                .foregroundStyle(transfer.wasInterrupted ? Color.orange : Color.secondary)
        case .preparing, .running:
            Image(systemName: transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(Color.accentColor)
        case .waitingForDecision:
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .paused:
            Image(systemName: "pause.circle.fill").foregroundStyle(Color.accentColor)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .completedWithErrors:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 6) {
            if transfer.state == .waitingForDecision {
                Button("Decide…") { openWindow(id: "main") }
                    .controlSize(.small)
                    .help("The question is shown in the main window")
            }
            if transfer.state.canRetry {
                Button {
                    queue.retry(transfer)
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .help(transfer.state == .completedWithErrors
                      ? "Retry the failed items"
                      : "Retry, continuing from where it stopped")
            }
            if transfer.state.canPause {
                Button {
                    queue.pause(transfer)
                } label: {
                    Image(systemName: "pause.circle")
                }
                .buttonStyle(.borderless)
                .help("Pause. Resume continues from here")
            }
            if transfer.state == .paused {
                Button {
                    queue.resume(transfer)
                } label: {
                    Label("Resume", systemImage: "play.fill")
                }
                .controlSize(.small)
                .help("Continue from where it was paused")
            }
            if transfer.state == .queued || transfer.state == .paused || transfer.state.isActive {
                Button {
                    queue.cancel(transfer)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Cancel")
            }
            if transfer.direction == .download, transfer.state == .completed || transfer.state == .completedWithErrors {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([transfer.localURL])
                } label: {
                    Image(systemName: "magnifyingglass.circle")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
            }
            if transfer.state.isFinished {
                Button {
                    queue.remove(transfer)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Remove from list")
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        if transfer.state.canRetry {
            Button("Retry") { queue.retry(transfer) }
        }
        if transfer.state.canPause {
            Button("Pause") { queue.pause(transfer) }
        }
        if transfer.state == .paused {
            Button("Resume") { queue.resume(transfer) }
        }
        if transfer.state == .queued || transfer.state == .paused {
            Button("Move to Top") { queue.moveToTop(transfer) }
        }
        if transfer.state == .queued || transfer.state == .paused || transfer.state.isActive {
            Button("Cancel") { queue.cancel(transfer) }
        }
        Divider()
        if transfer.direction == .download {
            Button("Show in Finder") {
                let url = FileManager.default.fileExists(atPath: transfer.localURL.path)
                    ? transfer.localURL : transfer.localURL.deletingLastPathComponent()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } else {
            Button("Show Source in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([transfer.localURL])
            }
        }
        Button("Copy Remote Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(transfer.remotePath, forType: .string)
        }
        if let errorText {
            Button("Copy Error") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(errorText, forType: .string)
            }
        }
        if transfer.state.isFinished {
            Divider()
            Button("Remove from List") { queue.remove(transfer) }
        }
    }

    // MARK: Text

    private var sizeText: String {
        let total = ByteCountFormatter.string(fromByteCount: transfer.bytesTotal, countStyle: .file)
        switch transfer.state {
        case .running, .waitingForDecision, .paused:
            let done = ByteCountFormatter.string(fromByteCount: transfer.bytesDone, countStyle: .file)
            return "\(done) of \(total)"
        case .completed, .completedWithErrors:
            return total
        default:
            return ""
        }
    }

    private var detailText: String {
        let route = transfer.direction == .upload
            ? "to \(transfer.remotePath)"
            : "to \(transfer.localURL.deletingLastPathComponent().path)"
        switch transfer.state {
        case .queued:
            let prefix = transfer.wasInterrupted ? "Interrupted when Conduit SSH quit" : "Queued"
            if transfer.session?.state != .connected {
                return "\(prefix) · resumes when \(transfer.connectionName) connects"
            }
            return transfer.wasInterrupted ? "\(prefix) · resuming soon" : "Queued · \(route)"
        case .preparing:
            return "Preparing… \(transfer.currentItem)"
        case .running:
            var parts: [String] = []
            if let speed = transfer.bytesPerSecond {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s")
                if speed > 0, transfer.bytesTotal > transfer.bytesDone {
                    parts.append(Self.remaining(seconds: Double(transfer.bytesTotal - transfer.bytesDone) / speed))
                }
            }
            if transfer.isDirectory {
                parts.append("\(transfer.filesDone + transfer.filesSkipped) of \(transfer.filesTotal) files")
            }
            if !transfer.currentItem.isEmpty, transfer.isDirectory {
                parts.append(transfer.currentItem)
            }
            return parts.isEmpty ? route : parts.joined(separator: " · ")
        case .waitingForDecision:
            return "Waiting for you to decide what to do with an existing file"
        case .paused:
            let percent = transfer.bytesTotal > 0 ? " at \(Int(transfer.fraction * 100))%" : ""
            return "Paused\(percent) · Resume continues from here"
        case .completed:
            return "Completed · " + filesSummary + route
        case .completedWithErrors:
            let failed = transfer.failedItems.count
            return "Completed with \(failed) error\(failed == 1 ? "" : "s") · " + filesSummary + route
        case .cancelled:
            return transfer.bytesDone > 0 ? "Cancelled · Retry continues where it stopped" : "Cancelled"
        case .failed(let message):
            return message
        }
    }

    private var filesSummary: String {
        guard transfer.isDirectory || transfer.filesSkipped > 0 else { return "" }
        var text = "\(transfer.filesDone) file\(transfer.filesDone == 1 ? "" : "s")"
        if transfer.filesSkipped > 0 { text += ", \(transfer.filesSkipped) skipped" }
        return text + " · "
    }

    private var errorText: String? {
        switch transfer.state {
        case .failed(let message):
            return message
        case .completedWithErrors:
            return transfer.failedItems
                .map { "\($0.relativePath.isEmpty ? transfer.name : $0.relativePath): \($0.message)" }
                .joined(separator: "\n")
        default:
            return nil
        }
    }

    private var detailColor: Color {
        switch transfer.state {
        case .failed: return .red
        case .completedWithErrors, .waitingForDecision: return .orange
        default: return .secondary
        }
    }

    private static func remaining(seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return (formatter.string(from: seconds) ?? "") + " left"
    }
}
