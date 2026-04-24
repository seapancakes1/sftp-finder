import SwiftUI
import MoorCore
import MoorMinecraft

struct JarUploadSheet: View {
    @ObservedObject var model: JarUploadModel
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
        // Note: `model.start()` is kicked off by the VM when the model
        // is created in `prepareModel(for:connection:)`. Starting here
        // too would re-invoke it on every view re-render.
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "tray.and.arrow.up.fill")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleString).font(.title3.weight(.semibold))
                Text(model.connection.nickname).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    private var titleString: String {
        switch model.phase {
        case .done: return "Upload Complete"
        case .failed, .expandFailed: return "Upload Failed"
        default: return "Upload jars to \(model.target.folderName)/"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .expanding:
            loading(label: "Reading dropped files…")
        case .expandFailed(let m):
            errorView(title: "Couldn't read drop", message: m)
        case .scanning(let done, let total, let current):
            scanningView(done: done, total: total, current: current)
        case .results:
            resultsView
        case .uploading(let done, let total, let current):
            uploadingView(done: done, total: total, current: current)
        case .done(let summary):
            doneView(summary: summary)
        case .failed(let m):
            errorView(title: "Upload failed", message: m)
        }
    }

    private func loading(label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.large)
            Text(label).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scanningView(done: Int, total: Int, current: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Checking jars…").font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                Text("\(done) of \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let current {
                Text(current).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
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
            Text(footerCopy)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private var footerCopy: String {
        switch model.target {
        case .mods:
            return "Uploads go to the server's mods folder. Client-only jars are skipped by default. Switch one on if you want to upload it anyway."
        case .plugins:
            return "Uploads go to the server's plugins folder. Plugins always run on the server, so everything is selected by default."
        }
    }

    private var statsRow: some View {
        let flagged = model.rows.filter { $0.classification.side == .clientOnly }.count
        let unknown = model.rows.filter { $0.classification.side == .unknown }.count
        let safe = model.rows.count - flagged - unknown
        return HStack(spacing: 14) {
            stat(count: safe, label: "server-safe", tint: .green, symbol: "checkmark.shield.fill")
            if flagged > 0 {
                stat(count: flagged, label: "client-only", tint: .red, symbol: "xmark.shield.fill")
            }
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
            Button("All Safe") { model.selectAllSafe() }
                .buttonStyle(.link).font(.caption)
            Button("All") { model.selectAll() }
                .buttonStyle(.link).font(.caption)
            Button("None") { model.deselectAll() }
                .buttonStyle(.link).font(.caption)
            Spacer()
            Text("\(model.rows.filter(\.shouldUpload).count) of \(model.rows.count) selected")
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
                        versionConflict: row.versionConflict,
                        isChecked: Binding(
                            get: { model.rows[idx].shouldUpload },
                            set: { model.rows[idx].shouldUpload = $0 }
                        ),
                        toggleHelp: "Upload to server's \(model.target.folderName)/ folder"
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

    // MARK: - Uploading

    private func uploadingView(done: Int, total: Int, current: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Uploading jars…").font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                Text("\(done) of \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let current {
                Text(current).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Done

    private func doneView(summary: JarUploadModel.SummaryDisplay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if summary.uploaded > 0 {
                Label("Uploaded \(summary.uploaded) jar\(summary.uploaded == 1 ? "" : "s").",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label("Nothing uploaded.", systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if summary.skipped > 0 {
                Text("\(summary.skipped) jar\(summary.skipped == 1 ? "" : "s") skipped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !summary.failures.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(summary.failures.count) failure\(summary.failures.count == 1 ? "" : "s")")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        ForEach(summary.failures) { failure in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(failure.filename).font(.caption.monospaced())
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
                Button("Cancel") { model.cancelActive(); onDismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Upload") { model.commitUpload() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.rows.filter(\.shouldUpload).isEmpty)
            case .uploading:
                Button("Cancel") { model.cancelActive() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            case .done, .failed, .expandFailed:
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            case .expanding, .scanning:
                Spacer()
                Button("Cancel") { model.cancelActive(); onDismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
    }
}
