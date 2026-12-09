import SwiftUI
import AppKit
import MoorCore

struct DeleteRemoteFolderSheet: View {
    // Owned by the sheet: created once per presentation. With
    // @ObservedObject and the model built inline in `.sheet`, every parent
    // re-render made a fresh model and reset the flow mid-way.
    @StateObject private var model: DeleteRemoteFolderModel
    let onDismiss: () -> Void

    init(model: @autoclosure @escaping () -> DeleteRemoteFolderModel, onDismiss: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 520)
        .onAppear { model.startScan() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "trash.slash.fill")
                .font(.title)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("Delete \(model.humanName)?")
                    .font(.title3.weight(.semibold))
                Text(model.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.reason)
                .font(.subheadline)

            scanRow

            Toggle(isOn: $model.backupFirst) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Back up first")
                    Text("Saves a zip of the current folder to your Downloads before deleting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!inReadyPhase)

            if model.requiresTypedConfirmation {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Type **\(model.expectedConfirmation)** to confirm.")
                        .font(.caption)
                    TextField("", text: $model.confirmationText, prompt: Text(model.expectedConfirmation))
                        .textFieldStyle(.roundedBorder)
                        .disabled(!inReadyPhase)
                        .autocorrectionDisabled()
                }
            }

            if case .working(let step) = model.phase {
                progressSection(step)
            }

            if case .finished(let backupURL) = model.phase {
                finishedSection(backupURL)
            }

            if case .failed(let message) = model.phase {
                Label(message, systemImage: "exclamationmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if case .scanFailed(let message) = model.phase {
                Label("Couldn't measure folder: \(message)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var scanRow: some View {
        GroupBox {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.secondary)
                switch model.phase {
                case .scanning:
                    ProgressView().controlSize(.small)
                    Text("Measuring folder contents…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .ready(let fileCount, let totalBytes):
                    Text("\(fileCount.formatted()) files · \(formatBytes(totalBytes))")
                        .font(.caption.monospacedDigit())
                case .scanFailed:
                    Text("Folder size unknown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .working, .finished, .failed:
                    Text("…")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func progressSection(_ step: DeleteRemoteFolderModel.StepProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fraction = step.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
            Text(step.description)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func finishedSection(_ backupURL: URL?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(model.humanName) deleted from server.", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
            if let backupURL {
                HStack(spacing: 6) {
                    Text("Backup saved:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(backupURL.lastPathComponent) {
                        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if case .finished = model.phase {
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") {
                    model.cancelActive()
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Delete", role: .destructive) {
                    model.commitDelete()
                }
                .keyboardShortcut(.defaultAction)
                .tint(.red)
                .disabled(!model.canDelete)
            }
        }
        .padding(16)
    }

    // MARK: - Helpers

    private var inReadyPhase: Bool {
        if case .ready = model.phase { return true }
        return false
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
