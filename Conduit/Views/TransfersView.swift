import SwiftUI

struct TransfersView: View {
    @ObservedObject var manager: TransferManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                if manager.activeCount > 0 {
                    Button("Cancel All") { manager.cancelAll() }
                        .buttonStyle(.borderless)
                }
                Button("Clear Finished") { manager.clearFinished() }
                    .buttonStyle(.borderless)
                    .disabled(manager.transfers.allSatisfy { !$0.isFinished })
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            List(manager.transfers) { transfer in
                TransferRow(transfer: transfer)
            }
            .listStyle(.plain)
        }
    }
}

private struct TransferRow: View {
    @ObservedObject var transfer: Transfer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(color)
                .font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(transfer.name).lineLimit(1)
                    Spacer()
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if transfer.state == .running {
                    ProgressView(value: transfer.fraction)
                        .progressViewStyle(.linear)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(transfer.state.isFailure ? .red : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !transfer.isFinished {
                Button {
                    transfer.cancel()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Cancel")
            } else if transfer.direction == .download, transfer.state == .completed {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: transfer.destination)])
                } label: {
                    Image(systemName: "magnifyingglass.circle")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
            }
        }
        .padding(.vertical, 2)
    }

    private var color: Color {
        switch transfer.state {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .accentColor
        }
    }

    private var detail: String {
        let done = ByteCountFormatter.string(fromByteCount: transfer.bytesDone, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: transfer.bytesTotal, countStyle: .file)
        switch transfer.state {
        case .running:
            let speed = transfer.speedDescription
            return "\(done) of \(total)" + (speed.isEmpty ? "" : " · \(speed)")
        case .completed: return total
        default: return ""
        }
    }

    private var subtitle: String {
        switch transfer.state {
        case .queued: return "Waiting…"
        case .running:
            return transfer.currentItem.isEmpty || transfer.currentItem == transfer.name
                ? "\(transfer.source) → \(transfer.destination)"
                : transfer.currentItem
        case .completed: return "Done · \(transfer.destination)"
        case .cancelled: return "Cancelled"
        case .failed(let message): return message
        }
    }
}

extension Transfer.State {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
