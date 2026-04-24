import SwiftUI
import MoorCore
import MoorMinecraft

/// Simple two-card picker that kicks off a `WorldExportModel` export.
/// While running, shows phase + folder + file count. Terminal state
/// offers a "Reveal in Finder" for local zips / a path label for
/// server backups.
struct WorldExportSheet: View {
    @ObservedObject var model: WorldExportModel
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 620, height: 540)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "globe.americas.fill")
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
        case .choosing: return "Export World"
        case .running: return "Exporting World…"
        case .done: return "Export Complete"
        case .failed: return "Export Failed"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .choosing:
            choosingView
        case .running(let destination, let phase, let folder, let done, let total):
            runningView(destination: destination, phase: phase, folder: folder, done: done, total: total)
        case .done(let summary):
            doneView(summary: summary)
        case .failed(let message):
            failedView(message: message)
        }
    }

    // MARK: - Choosing

    private var choosingView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(foldersLabel)
                .font(.subheadline.weight(.medium))
            Text("Exports a copy of the world data from the server. The active world stays in place.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Label("Stop the server for a consistent snapshot. A running server can save mid-copy and leave the backup with partially-written chunk files.", systemImage: "exclamationmark.triangle.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.orange.opacity(0.1))
                )

            HStack(spacing: 12) {
                destinationCard(
                    destination: .serverBackup,
                    title: "Back up on server",
                    subtitle: "Copy to /backups/moor-world-<date>/ on the server. Uses ~2× bandwidth (download + re-upload), no local disk.",
                    systemImage: "externaldrive.fill.badge.timemachine"
                )
                destinationCard(
                    destination: .localZip,
                    title: "Download as .zip",
                    subtitle: "Download each folder, compress to a single .zip in ~/Downloads/. Easy to move off-site.",
                    systemImage: "arrow.down.doc.fill"
                )
            }

            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var foldersLabel: String {
        let count = model.worldFolders.count
        let list = model.folderListDisplay
        return "Exporting \(count) world folder\(count == 1 ? "" : "s"): \(list)"
    }

    private func destinationCard(
        destination: WorldExportModel.Destination,
        title: String,
        subtitle: String,
        systemImage: String
    ) -> some View {
        Button {
            model.start(destination: destination)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text(title).font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Running

    private func runningView(
        destination: WorldExportModel.Destination,
        phase: WorldExporter.Progress.Phase,
        folder: String?,
        done: Int,
        total: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(destinationLabel(destination))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(phaseLabel(phase: phase, folder: folder))
                .font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(min(done, total)), total: Double(total))
                Text("\(done) of \(total) file\(total == 1 ? "" : "s")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let folder {
                Text(folder)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
    }

    private func phaseLabel(phase: WorldExporter.Progress.Phase, folder: String?) -> String {
        switch phase {
        case .scanning: return "Scanning world files…"
        case .downloading:
            if let folder { return "Downloading \(folder)…" }
            return "Downloading…"
        case .uploading:
            if let folder { return "Uploading \(folder) to backup folder…" }
            return "Uploading backup…"
        case .zipping: return "Compressing .zip…"
        }
    }

    private func destinationLabel(_ destination: WorldExportModel.Destination) -> String {
        switch destination {
        case .serverBackup: return "Destination: server-side backup"
        case .localZip: return "Destination: local .zip download"
        }
    }

    // MARK: - Done

    private func doneView(summary: WorldExportModel.Summary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                "\(summary.filesProcessed) file\(summary.filesProcessed == 1 ? "" : "s") · \(byteCount(summary.totalBytes))",
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
            .font(.subheadline.weight(.medium))

            if let serverPath = summary.serverPath {
                GroupBox {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Server path").font(.caption.weight(.semibold))
                        Text(serverPath)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let zipURL = summary.zipURL {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Local archive").font(.caption.weight(.semibold))
                        Text(zipURL.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                        Button("Show in Finder") { model.revealInFinder() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer()
        }
        .padding(16)
    }

    private func failedView(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Export failed", systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            switch model.phase {
            case .choosing:
                Spacer()
                Button("Close") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
            case .running:
                Button("Cancel") { model.cancelActive() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
            case .done, .failed:
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func byteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
