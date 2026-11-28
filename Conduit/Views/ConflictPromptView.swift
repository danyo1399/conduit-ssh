import SwiftUI

/// "File already exists" question, like Cyberduck's transfer prompt.
struct ConflictPromptView: View {
    let request: ConflictRequest
    let onAnswer: (_ action: ConflictAction?, _ applyToAll: Bool) -> Void

    @State private var applyToAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("“\(request.itemName)” already exists")
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text("in \(request.destinationDescription)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(request.direction == .upload ? "Uploading “\(request.transferName)”" : "Downloading “\(request.transferName)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("")
                    Text("Size").font(.caption).foregroundStyle(.secondary)
                    Text("Modified").font(.caption).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Existing").fontWeight(.medium)
                    Text(size(request.existingSize)).monospacedDigit()
                    Text(date(request.existingModified))
                }
                GridRow {
                    Text(request.direction == .upload ? "Uploading" : "Downloading").fontWeight(.medium)
                    Text(size(request.incomingSize)).monospacedDigit()
                    Text(date(request.incomingModified))
                }
            }
            .font(.callout)

            if request.canResume {
                Text("The existing file is smaller. Resume continues from its end.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Do the same for other existing files in this transfer", isOn: $applyToAll)

            HStack {
                Button("Cancel Transfer", role: .cancel) { onAnswer(nil, false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Skip") { onAnswer(.skip, applyToAll) }
                Button("Rename") { onAnswer(.rename, applyToAll) }
                    .help("Keep both: the new copy gets a numbered name")
                Button("Resume") { onAnswer(.resume, applyToAll) }
                    .disabled(!request.canResume && !applyToAll)
                    .help(applyToAll
                          ? "Continue partial files; files that are already complete are skipped"
                          : "Continue from the end of the existing file")
                Button("Overwrite") { onAnswer(.overwrite, applyToAll) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled()
    }

    private func size(_ value: UInt64?) -> String {
        guard let value else { return "--" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    private func date(_ value: Date?) -> String {
        guard let value else { return "--" }
        return value.formatted(date: .abbreviated, time: .shortened)
    }
}
