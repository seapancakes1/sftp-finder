import SwiftUI
import MoorCore
import MoorMinecraft

struct ModpackInstallSheet: View {
    @ObservedObject var model: ModpackInstallModel
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 560)
        .onAppear { model.start() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "shippingbox.and.arrow.backward.fill")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleString)
                    .font(.title3.weight(.semibold))
                Text(model.mrpackURL.lastPathComponent)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(16)
    }

    private var titleString: String {
        switch model.phase {
        case .preview(let index, _, _, _): return "Install: \(index.name)"
        case .done: return "Install Complete"
        case .failed: return "Install Failed"
        case .readFailed: return "Can't Read Modpack"
        default: return "Modpack"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                switch model.phase {
                case .reading:
                    readingSection
                case .readFailed(let message):
                    errorSection(title: "Could not read this .mrpack", message: message)
                case .preview(let index, let overrideCount, let installCount, let skipCount):
                    previewSection(
                        index: index,
                        overrideCount: overrideCount,
                        installCount: installCount,
                        skipCount: skipCount
                    )
                case .installing(let progress):
                    installingSection(progress: progress)
                case .done(let summary):
                    doneSection(summary: summary)
                case .failed(let message):
                    errorSection(title: "Install failed", message: message)
                }
            }
            .padding(16)
        }
    }

    // MARK: - Sections

    private var readingSection: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reading modpack manifest…")
                .foregroundStyle(.secondary)
        }
    }

    private func previewSection(
        index: ModrinthIndex,
        overrideCount: Int,
        installCount: Int,
        skipCount: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    metadataRow("Pack version", index.versionId)
                    if let mc = index.minecraftVersion {
                        metadataRow("Minecraft", mc)
                    }
                    if let loader = index.loader {
                        let text = index.loaderVersion.map { "\(loader.rawValue.capitalized) \($0)" } ?? loader.rawValue.capitalized
                        metadataRow("Loader", text)
                    }
                    if let summary = index.summary, !summary.isEmpty {
                        metadataRow("Summary", summary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    countRow(symbol: "checkmark.circle.fill",
                             tint: .green,
                             text: "\(installCount) server mods will be installed")
                    if skipCount > 0 {
                        countRow(symbol: "xmark.circle",
                                 tint: .secondary,
                                 text: "\(skipCount) client-only mods will be skipped")
                    }
                    if overrideCount > 0 {
                        countRow(symbol: "doc.on.doc",
                                 tint: .blue,
                                 text: "\(overrideCount) override files will be copied")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("Files will upload to the connection's default path. Client-only mods (`env.server == \"unsupported\"`) are skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func installingSection(progress: ModpackInstaller.Progress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(phaseLabel(progress.phase))
                .font(.subheadline.weight(.medium))
            if progress.filesTotal > 0 {
                ProgressView(value: Double(progress.filesDone), total: Double(progress.filesTotal))
                Text("\(progress.filesDone) of \(progress.filesTotal) files")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let current = progress.currentFile {
                Text(current)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func doneSection(summary: ModpackInstallModel.SummaryDisplay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Installed \(summary.installed) file\(summary.installed == 1 ? "" : "s").",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            if summary.overridesCopied > 0 {
                Text("Copied \(summary.overridesCopied) override file\(summary.overridesCopied == 1 ? "" : "s").")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if summary.skippedClientOnly > 0 {
                Text("Skipped \(summary.skippedClientOnly) client-only mod\(summary.skippedClientOnly == 1 ? "" : "s").")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !summary.failures.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(summary.failures.count) failure\(summary.failures.count == 1 ? "" : "s")")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        ForEach(summary.failures) { failure in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(failure.path)
                                    .font(.caption.monospaced())
                                Text(failure.reason)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func errorSection(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            switch model.phase {
            case .preview:
                Button("Cancel") {
                    model.cancelActive()
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Install") {
                    model.confirmInstall()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            case .installing:
                Button("Cancel") {
                    model.cancelActive()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
            case .done, .failed, .readFailed:
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            case .reading:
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

    // MARK: - Helpers

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .frame(width: 100, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(value)
                .textSelection(.enabled)
            Spacer()
        }
        .font(.callout)
    }

    private func countRow(symbol: String, tint: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text)
            Spacer()
        }
        .font(.callout)
    }

    private func phaseLabel(_ phase: ModpackInstaller.Progress.Phase) -> String {
        switch phase {
        case .preparing: return "Preparing…"
        case .downloading: return "Downloading + uploading mods…"
        case .applyingOverrides: return "Copying overrides to server…"
        case .done: return "Finishing up…"
        }
    }
}
