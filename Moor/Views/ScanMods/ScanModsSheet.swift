import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft

struct ScanModsSheet: View {
    @ObservedObject var model: ScanModsModel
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
        .onAppear { model.start() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "magnifyingglass.circle.fill")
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
        default: return "Scan mods/ for client-only jars"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .listing:
            loading(label: "Listing mods on server…")
        case .listFailed(let message):
            errorView(title: "Couldn't list mods", message: message)
        case .scanning(let done, let total, let current):
            scanningView(done: done, total: total, current: current)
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

    // MARK: - Scanning

    private func scanningView(done: Int, total: Int, current: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloading + classifying jars…")
                .font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                Text("\(done) of \(total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let current {
                Text(current)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Results

    private var resultsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            statsRow
            controlBar
            rowList
            Text("Removed jars are backed up to a zip in your Downloads folder before deletion.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private var statsRow: some View {
        let flagged = model.rows.filter { $0.classification.side == .clientOnly }.count
        let unknown = model.rows.filter { $0.classification.side == .unknown }.count
        let safe = model.rows.count - flagged - unknown
        return HStack(spacing: 14) {
            stat(count: safe, label: "server-safe", tint: .green, symbol: "checkmark.shield.fill")
            stat(count: flagged, label: "flagged client-only", tint: .red, symbol: "xmark.shield.fill")
            if unknown > 0 {
                stat(count: unknown, label: "unknown", tint: .secondary, symbol: "questionmark.circle")
            }
            Spacer()
        }
    }

    private func stat(count: Int, label: String, tint: Color, symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text("\(count)").fontWeight(.medium)
            Text(label).foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    private var controlBar: some View {
        HStack(spacing: 12) {
            Button("All Flagged") { model.selectAllFlagged() }
                .buttonStyle(.link)
                .font(.caption)
            Button("Confirmed Only") { model.selectConfirmedOnly() }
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
                    ClientModScanRowView(
                        filename: row.filename,
                        size: row.size,
                        classification: row.classification,
                        isChecked: Binding(
                            get: { model.rows[idx].shouldRemove },
                            set: { model.rows[idx].shouldRemove = $0 }
                        ),
                        toggleHelp: "Remove from server (backup first)"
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

    private func applyingView(step: ScanModsModel.ApplyStep, done: Int, total: Int) -> some View {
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

    private func applyLabel(_ step: ScanModsModel.ApplyStep) -> String {
        switch step {
        case .backingUp: return "Backing up jars to Downloads zip…"
        case .removing: return "Removing jars from server…"
        case .signalling: return "Refreshing Finder…"
        }
    }

    // MARK: - Done

    private func doneView(summary: ScanModsModel.SummaryDisplay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if summary.removed > 0 {
                Label("Removed \(summary.removed) jar\(summary.removed == 1 ? "" : "s").",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label("No jars removed.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            if summary.skipped > 0 {
                Text("\(summary.skipped) jar\(summary.skipped == 1 ? "" : "s") kept.")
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
                Button("Apply") { model.commitRemoval() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.rows.filter(\.shouldRemove).isEmpty)
            case .applying:
                Button("Cancel") { model.cancelActive() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            case .done, .failed, .listFailed:
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            case .listing, .scanning:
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
