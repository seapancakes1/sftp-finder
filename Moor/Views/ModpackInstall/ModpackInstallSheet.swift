import SwiftUI
import MoorCore
import MoorMinecraft
import AppKit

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
        .frame(width: 640, height: 600)
        // `model.start()` fires from the VM when the model is created
        // in `prepareModel(for:connection:)`. Re-starting from onAppear
        // would cancel + restart the plan/install task on re-renders.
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
        case .preview(let index, _, _): return "Install: \(index.name)"
        case .done: return "Install Complete"
        case .failed: return "Install Failed"
        case .readFailed: return "Can't Read Modpack"
        case .planning(let name): return "Install: \(name)"
        case .checkingVersions(let name, _, _): return "Install: \(name)"
        default: return "Modpack"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .reading:
            loadingView(label: "Reading modpack…")
        case .readFailed(let message):
            errorView(title: "Could not read this .mrpack", message: message)
        case .planning:
            loadingView(label: "Checking server for existing mods…")
        case .checkingVersions(_, let done, let total):
            checkingVersionsView(done: done, total: total)
        case .preview(let index, let plan, let overrideCount):
            previewView(index: index, plan: plan, overrideCount: overrideCount)
        case .installing(let progress):
            installingView(progress: progress)
        case .done(let summary):
            doneView(summary: summary)
        case .failed(let message):
            errorView(title: "Install failed", message: message)
        }
    }

    private func checkingVersionsView(done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Checking that mods match your server…")
                .font(.subheadline.weight(.medium))
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                Text("\(done) of \(total) checked")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Spacer()
        }
        .padding(16)
    }

    private func loadingView(label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.large)
            Text(label)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Preview (with per-mod checkboxes)

    @ViewBuilder
    private func previewView(index: ModrinthIndex, plan: ModUpdatePlan, overrideCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let mismatch = model.packWideMCMismatch {
                packWideMCBanner(mismatch)
            }
            packMetadataBox(index: index)
            selectionStatsRow(plan: plan)
            selectionControlBar(plan: plan)
            modList(plan: plan)
            if !plan.orphans.isEmpty {
                orphansSection(plan: plan)
            }
            if overrideCount > 0 {
                overridesToggle(count: overrideCount)
            }
            if hasBackupNeeded(plan: plan) {
                backupToggle
            }
        }
        .padding(16)
        .alert(item: $model.pendingOrphanConfirmation) { confirmation in
            Alert(
                title: Text("Remove \(confirmation.count) existing jar\(confirmation.count == 1 ? "" : "s")?"),
                message: Text("These jars aren't in the new modpack. They'll be backed up first (\(model.useServerSideBackup ? "on the server" : "to your Downloads folder")) then removed. Continue?"),
                primaryButton: .destructive(Text("Remove + Install"), action: {
                    model.proceedWithInstall()
                }),
                secondaryButton: .cancel(Text("Cancel"), action: {
                    model.cancelOrphanConfirmation()
                })
            )
        }
    }

    private func packWideMCBanner(_ mismatch: ModpackInstallModel.PackWideMCMismatch) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Minecraft version mismatch")
                    .font(.subheadline.weight(.semibold))
                Text("This modpack targets Minecraft **\(mismatch.packVersion)**. Your server runs **\(mismatch.serverVersion)**. Mods may fail to load.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.5)
        )
    }

    private func hasBackupNeeded(plan: ModUpdatePlan) -> Bool {
        // Backup destination is relevant whenever either:
        //   - any replacement will happen (plan.backupTargets non-empty)
        //   - user has selected any orphans for removal
        if !plan.backupTargets.isEmpty { return true }
        return !model.selectedOrphanPaths.isEmpty
    }

    private var backupToggle: some View {
        Toggle(isOn: $model.useServerSideBackup) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Back up on server (no download)")
                Text(model.useServerSideBackup
                     ? "Renames replaced + removed jars into /backups/moor-modpack-<timestamp>/ on the server."
                     : "Downloads replaced + removed jars and saves a zip to your Downloads folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func orphansSection(plan: ModUpdatePlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                Text("Not in this modpack (\(plan.orphans.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("All") { model.selectAllOrphans(in: plan) }
                    .buttonStyle(.link).font(.caption)
                Button("None") { model.deselectAllOrphans() }
                    .buttonStyle(.link).font(.caption)
                Text("\(model.selectedOrphanPaths.count) marked")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text("These jars currently exist on the server but the new modpack doesn't include them. Mark any you want to remove; we'll back them up before deletion.")
                .font(.caption)
                .foregroundStyle(.secondary)
            let sortedOrphans = plan.orphans.sorted {
                $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(sortedOrphans, id: \.remotePath) { orphan in
                        OrphanRowView(
                            orphan: orphan,
                            isSelected: model.selectedOrphanPaths.contains(orphan.remotePath),
                            onToggle: { model.toggleOrphanRemoval(path: orphan.remotePath) }
                        )
                    }
                }
            }
            .frame(maxHeight: 160)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
        }
    }

    private func packMetadataBox(index: ModrinthIndex) -> some View {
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
    }

    private func selectionStatsRow(plan: ModUpdatePlan) -> some View {
        let selected = model.selectedPaths
        var newCount = 0, updateCount = 0, skipCount = 0, clientOnlyCount = 0
        for decision in plan.decisions {
            let isSelected = selected.contains(decision.incoming.path)
            let clientOnly = !decision.incoming.shouldInstallOnServer
            if !isSelected {
                if clientOnly { clientOnlyCount += 1 }
                continue
            }
            switch decision.classification {
            case .new: newCount += 1
            case .replacingExistingVersion: updateCount += 1
            case .alreadyInstalled: skipCount += 1
            }
        }
        return HStack(spacing: 12) {
            statPill(count: newCount, label: "new", tint: .blue, systemImage: "plus.circle.fill")
            statPill(count: updateCount, label: "updates", tint: .orange, systemImage: "arrow.up.circle.fill")
            statPill(count: skipCount, label: "already installed", tint: .secondary, systemImage: "checkmark.seal.fill")
            if clientOnlyCount > 0 {
                statPill(count: clientOnlyCount, label: "client-only skipped", tint: .gray, systemImage: "xmark.circle")
            }
            Spacer()
        }
    }

    private func statPill(count: Int, label: String, tint: Color, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text("\(count)").fontWeight(.medium)
            Text(label).foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    private func selectionControlBar(plan: ModUpdatePlan) -> some View {
        let updateCount = plan.decisions.reduce(into: 0) { count, decision in
            if case .replacingExistingVersion = decision.classification { count += 1 }
        }
        return HStack(spacing: 12) {
            Button("Select All") { model.selectAll(in: plan) }
                .buttonStyle(.link)
                .font(.caption)
            Button("Defaults") { model.selectDefaults(in: plan) }
                .buttonStyle(.link)
                .font(.caption)
            Button("Updates Only") { model.selectUpdatesOnly(in: plan) }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(updateCount == 0)
            Button("None") { model.deselectAll() }
                .buttonStyle(.link)
                .font(.caption)
            Spacer()
            Text("\(model.selectedPaths.count) of \(plan.decisions.count) selected")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func modList(plan: ModUpdatePlan) -> some View {
        // Auto-selected rows bubble to the top so the user's eye lands
        // on what's going to install by default; rejected rows (client-
        // only, DB-flagged, already-installed) sit below alphabetically.
        // Order is derived from the snapshot `initiallyAutoSelectedPaths`
        // so live toggles don't shuffle the list.
        let sorted = plan.decisions.sorted { lhs, rhs in
            let lhsAuto = model.initiallyAutoSelectedPaths.contains(lhs.incoming.path)
            let rhsAuto = model.initiallyAutoSelectedPaths.contains(rhs.incoming.path)
            if lhsAuto != rhsAuto { return lhsAuto }
            return lhs.incoming.path.localizedStandardCompare(rhs.incoming.path) == .orderedAscending
        }
        return ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(sorted, id: \.incoming.path) { decision in
                    ModRowView(
                        decision: decision,
                        isSelected: model.selectedPaths.contains(decision.incoming.path),
                        clientOnlyFlag: model.clientOnlyConflicts[decision.incoming.path],
                        versionConflict: model.versionConflicts[decision.incoming.path],
                        onToggle: { model.toggleSelection(path: decision.incoming.path) }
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

    private func overridesToggle(count: Int) -> some View {
        Toggle(isOn: $model.includeOverrides) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Include \(count) extra file\(count == 1 ? "" : "s")")
                Text("Configs, scripts, and resource packs that ship with this modpack.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Installing

    private func installingView(progress: ModpackInstaller.Progress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(phaseLabel(progress.phase))
                .font(.subheadline.weight(.medium))
            if progress.filesTotal > 0 {
                ProgressView(value: Double(progress.filesDone), total: Double(progress.filesTotal))
                Text("\(progress.filesDone) of \(progress.filesTotal)")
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
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Done

    private func doneView(summary: ModpackInstallModel.SummaryDisplay) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(doneHeadline(summary: summary), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(doneDetailLine(summary: summary))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let backupURL = summary.backupArchiveURL {
                HStack(spacing: 6) {
                    Text("Replaced jars backed up:").font(.caption).foregroundStyle(.secondary)
                    Button(backupURL.lastPathComponent) {
                        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            if let serverPath = summary.serverBackupDirectoryPath {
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
            Spacer()
        }
        .padding(16)
    }

    private func doneHeadline(summary: ModpackInstallModel.SummaryDisplay) -> String {
        let total = summary.installed + summary.updated
        if total == 0 { return "Nothing to install." }
        var parts: [String] = []
        if summary.installed > 0 { parts.append("\(summary.installed) installed") }
        if summary.updated > 0 { parts.append("\(summary.updated) updated") }
        return parts.joined(separator: ", ") + "."
    }

    private func doneDetailLine(summary: ModpackInstallModel.SummaryDisplay) -> String {
        var parts: [String] = []
        if summary.overridesCopied > 0 { parts.append("\(summary.overridesCopied) override file\(summary.overridesCopied == 1 ? "" : "s") copied") }
        if summary.orphansRemoved > 0 { parts.append("\(summary.orphansRemoved) orphan\(summary.orphansRemoved == 1 ? "" : "s") removed") }
        if summary.alreadyInstalled > 0 { parts.append("\(summary.alreadyInstalled) already installed (skipped)") }
        return parts.isEmpty ? "" : parts.joined(separator: " · ")
    }

    // MARK: - Error

    private func errorView(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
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
                .disabled(model.selectedPaths.isEmpty && !model.includeOverrides)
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
            case .reading, .planning, .checkingVersions:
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

    private func phaseLabel(_ phase: ModpackInstaller.Progress.Phase) -> String {
        switch phase {
        case .preparing: return "Preparing…"
        case .backingUp: return "Backing up jars that will be replaced…"
        case .removingOldVersions: return "Removing old versions…"
        case .downloading: return "Installing mods…"
        case .applyingOverrides: return "Copying extra files…"
        case .done: return "Finishing up…"
        }
    }
}

// MARK: - Mod row

private struct OrphanRowView: View {
    let orphan: ExistingRemoteFile
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.red : Color.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(orphan.filename)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(sizeString)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(orphan.remotePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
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
        return formatter.string(fromByteCount: orphan.size)
    }
}

private struct ModRowView: View {
    let decision: ModUpdateDecision
    let isSelected: Bool
    /// Non-nil when any signal (path convention, bundled DB, or Modrinth
    /// `server_side`) disagrees with the manifest's `env.server`. Surfaces
    /// as a warning pill so the user can override.
    let clientOnlyFlag: ClientModClassification?
    /// Non-nil + `hasMismatch` when Modrinth reports a MC or loader
    /// mismatch vs the server's detected versions. Informational — doesn't
    /// change default selection.
    let versionConflict: VersionConflict?
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(filename)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(sizeString)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        ForEach(tagModels, id: \.id) { tag in
                            tagView(tag)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Derived

    private var filename: String {
        (decision.incoming.path as NSString).lastPathComponent
    }

    private var sizeString: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: decision.incoming.fileSize)
    }

    private struct TagModel: Identifiable {
        let id: String
        let text: String
        let systemImage: String
        let tint: Color
    }

    private var tagModels: [TagModel] {
        var tags: [TagModel] = []

        // Classification tag
        switch decision.classification {
        case .new:
            tags.append(TagModel(id: "cls", text: "New", systemImage: "plus.circle.fill", tint: .blue))
        case .replacingExistingVersion(_, let oldFilename):
            tags.append(TagModel(
                id: "cls",
                text: "Update (was \(oldFilename))",
                systemImage: "arrow.up.circle.fill",
                tint: .orange
            ))
        case .alreadyInstalled:
            tags.append(TagModel(
                id: "cls",
                text: "Already installed",
                systemImage: "checkmark.seal.fill",
                tint: .secondary
            ))
        }

        // Env tag
        switch decision.incoming.env?.server {
        case .some(.unsupported):
            tags.append(TagModel(
                id: "env",
                text: "Client-only",
                systemImage: "xmark.shield.fill",
                tint: .red
            ))
        case .some(.optional):
            tags.append(TagModel(
                id: "env",
                text: "Optional",
                systemImage: "questionmark.circle",
                tint: .secondary
            ))
        default:
            break
        }

        // Conflict — manifest claims server-safe but we have evidence it's
        // actually client-only (bundled DB, shaderpacks/ path convention,
        // or Modrinth `server_side == "unsupported"`). Orange warning
        // styling distinguishes inferred flags from the red shield the
        // env-based "Client-only" pill uses when the manifest itself
        // declares unsupported.
        if clientOnlyFlag != nil {
            tags.append(TagModel(
                id: "client-only",
                text: "Client-only",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange
            ))
        }

        // Version conflicts — from Modrinth /version_file/{sha1} lookup.
        // Shows MC and/or loader mismatches as informational warning pills.
        // Rows stay selected (user decides); this is advisory, not blocking.
        if let versionConflict, versionConflict.hasMismatch {
            if case .mismatch(let serverVer, _) = versionConflict.mc {
                tags.append(TagModel(
                    id: "mc",
                    text: "MC mismatch (server \(serverVer))",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange
                ))
            }
            if case .mismatch(let serverLoader, let modLoaders) = versionConflict.loader {
                let modLoaderText = modLoaders.first?.capitalized ?? "unknown"
                tags.append(TagModel(
                    id: "loader",
                    text: "Loader: \(modLoaderText) \u{2260} \(serverLoader.capitalized)",
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange
                ))
            }
        }

        return tags
    }

    private func tagView(_ tag: TagModel) -> some View {
        HStack(spacing: 3) {
            Image(systemName: tag.systemImage)
            Text(tag.text)
        }
        .font(.caption2)
        .foregroundStyle(tag.tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(
            Capsule().fill(tag.tint.opacity(0.12))
        )
    }
}
