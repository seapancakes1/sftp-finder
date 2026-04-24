import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft

/// Review sheet for the plugins/ folder scan. Parallel to `ScanModsSheet`
/// but without the classification / update / version-conflict machinery —
/// plugins are server-side by design, so every row is "server-safe" and
/// the UI reduces to a simple filename + size list with remove toggles.
struct ScanPluginsSheet: View {
    @ObservedObject var model: ScanPluginsModel
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 640, height: 600)
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleString)
                    .font(.title3.weight(.semibold))
                Text(model.connection.nickname)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    private var titleString: String {
        switch model.phase {
        case .done: return "Scan Complete"
        case .failed, .listFailed: return "Scan Failed"
        default: return "Scan plugins folder"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .listing:
            loading(label: "Listing plugins on server…")
        case .listFailed(let message):
            errorView(title: "Couldn't list plugins", message: message)
        case .results:
            resultsView
        case .applying(let step, let done, let total):
            applyingView(step: step, done: done, total: total)
        case .done(let summary):
            doneView(summary: summary)
        case .failed(let message):
            errorView(title: "Scan failed", message: message)
        }
    }

    private func loading(label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.large)
            Text(label).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Results

    private var resultsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            controlBar
            rowList
            backupToggle
            Text("Plugins always run on the server, so there's no client-only check here. Select the ones you want to remove and Moor will back them up first.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private var backupToggle: some View {
        Toggle(isOn: $model.serverSideBackup) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Back up on server (no download)")
                Text(model.serverSideBackup
                     ? "Moves removed jars to /backups/moor-plugin-scan-<timestamp>/ on the server."
                     : "Downloads every removed jar and saves a zip to your Downloads folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 12) {
            Button("All") { model.selectAll() }
                .buttonStyle(.link)
                .font(.caption)
            Button("None") { model.deselectAll() }
                .buttonStyle(.link)
                .font(.caption)
            Spacer()
            Text("\(model.rows.filter(\.shouldRemove).count) of \(model.rows.count) marked for removal")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var rowList: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(model.rows.indices, id: \.self) { idx in
                    let row = model.rows[idx]
                    PluginRowView(
                        filename: row.filename,
                        size: row.size,
                        isChecked: Binding(
                            get: { model.rows[idx].shouldRemove },
                            set: { model.rows[idx].shouldRemove = $0 }
                        )
                    )
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .frame(maxHeight: .infinity)
    }

    // MARK: - Applying

    private func applyingView(step: ScanPluginsModel.ApplyStep, done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(applyLabel(step))
                .font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                Text("\(done) of \(total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Spacer()
        }
        .padding(16)
    }

    private func applyLabel(_ step: ScanPluginsModel.ApplyStep) -> String {
        switch step {
        case .backingUp:
            return model.serverSideBackup
                ? "Backing up plugins on server…"
                : "Backing up plugins to Downloads zip…"
        case .removing: return "Removing plugins from server…"
        case .signalling: return "Refreshing Finder…"
        }
    }

    // MARK: - Done

    private func doneView(summary: ScanPluginsModel.SummaryDisplay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if summary.removed > 0 {
                Label("Removed \(summary.removed) plugin\(summary.removed == 1 ? "" : "s").",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label("No plugins removed.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            if summary.skipped > 0 {
                Text("\(summary.skipped) plugin\(summary.skipped == 1 ? "" : "s") kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let backupURL = summary.backupArchiveURL {
                HStack(spacing: 6) {
                    Text("Backup saved:").font(.caption).foregroundStyle(.secondary)
                    Button(backupURL.lastPathComponent) {
                        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            if let serverPath = summary.serverBackupPath {
                HStack(spacing: 6) {
                    Text("Server backup at:").font(.caption).foregroundStyle(.secondary)
                    Text(serverPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if !summary.failures.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(summary.failures.count) failure\(summary.failures.count == 1 ? "" : "s")")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        ForEach(summary.failures) { failure in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(failure.path).font(.caption.monospaced())
                                Text(failure.reason).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer()
        }
        .padding(16)
    }

    private func errorView(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            switch model.phase {
            case .results:
                Button("Cancel") {
                    model.cancelActive()
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Remove") { model.commitRemoval() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.rows.contains(where: { $0.shouldRemove }))
            case .applying:
                Button("Cancel") { model.cancelActive() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            case .done, .failed, .listFailed:
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            case .listing:
                Spacer()
                Button("Cancel") {
                    model.cancelActive()
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
    }
}

// MARK: - Row view

/// Lightweight row for the plugins scan — no classification pills, no
/// version pills, no update checkbox. Just filename + size + remove.
private struct PluginRowView: View {
    let filename: String
    let size: Int64
    @Binding var isChecked: Bool

    var body: some View {
        Button(action: { isChecked.toggle() }) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                    .help("Remove from server (backup first)")
                HStack(spacing: 4) {
                    Text(filename)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(sizeString)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sizeString: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }
}
