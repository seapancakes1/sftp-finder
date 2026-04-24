import SwiftUI
import MoorCore
import MoorMinecraft

/// Iterates every enabled `ConnectionDetailSectionProvider` and renders each
/// provider's detail body stacked vertically. Providers that return `nil`
/// contribute nothing, so a connection with no matching plugins renders an
/// empty VStack (zero height).
///
/// Also surfaces Minecraft-specific actions that need access to the Moor
/// app's `ConnectionListViewModel` — specifically the **Scan for client-only
/// mods** button, which can't live inside the plugin's AnyView because that
/// runs in the MoorMinecraft module without app-level dependencies.
///
/// The `detectionVersion` binding forces a re-query whenever a detector
/// persists new state — the providers read from `PluginStateStore` on each
/// body evaluation and SwiftUI won't otherwise know to refresh.
struct ConnectionDetailPluginSections: View {
    let connection: ServerConnection
    @EnvironmentObject private var list: ConnectionListViewModel

    var body: some View {
        // Observing `detectionVersion` makes SwiftUI re-evaluate `sections`
        // after any detector writes through PluginStateStore.
        let _ = list.detectionVersion
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sections, id: \.providerID) { item in
                item.view
            }
            if hasMinecraftDetection {
                minecraftActions
            }
        }
    }

    private struct SectionItem {
        let providerID: String
        let view: AnyView
    }

    @MainActor
    private var sections: [SectionItem] {
        MoorPluginRegistry.shared.detailSectionProviders().compactMap { provider in
            guard let body = provider.detailSection(for: connection) else { return nil }
            return SectionItem(providerID: provider.id, view: body)
        }
    }

    // MARK: - Minecraft-aware actions (app-side)

    private var cachedDetection: MinecraftDetection? {
        PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
    }

    private var hasMinecraftDetection: Bool { cachedDetection != nil }

    /// `true` when the server has `mods/` at its detected root — drives
    /// the Scan Mods button visibility. Forge/Fabric/NeoForge servers
    /// (including Mohist/Arclight hybrids) will have this; pure Paper
    /// servers won't.
    private var hasModsFolder: Bool {
        cachedDetection?.existingFolders.contains(.mods) ?? false
    }

    /// `true` when the server has `plugins/` — drives Scan Plugins
    /// visibility. Paper/Spigot/Bukkit + hybrids will have this; pure
    /// Forge/Fabric servers won't.
    private var hasPluginsFolder: Bool {
        cachedDetection?.existingFolders.contains(.plugins) ?? false
    }

    /// `true` when at least one world folder exists — drives Export
    /// World visibility. Bare vanilla saves go to `world/`; Nether /
    /// End dims only appear once generated, so the explorer adapts.
    private var hasAnyWorldFolder: Bool {
        guard let folders = cachedDetection?.existingFolders else { return false }
        return folders.contains(.world)
            || folders.contains(.worldNether)
            || folders.contains(.worldTheEnd)
    }

    private var minecraftActions: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if let snapshot = list.modUpdateSnapshot(for: connection.id),
                   snapshot.updateCount > 0 {
                    updateBanner(snapshot: snapshot)
                }
                HStack(spacing: 8) {
                    if hasModsFolder {
                        modScanControl
                    }
                    if hasPluginsFolder {
                        pluginScanControl
                    }
                    configsButton
                    logsButton
                    if hasAnyWorldFolder {
                        worldExportButton
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Server Tools", systemImage: "wrench.and.screwdriver.fill")
                .font(.headline)
        }
    }

    /// Non-intrusive banner above Scan Mods — surfaces the background-
    /// check result when N mods have newer Modrinth versions. Clicking
    /// Review opens Scan Mods; clicking the × dismisses the banner until
    /// the next daily check finds a fresher snapshot.
    private func updateBanner(snapshot: ModUpdateSnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.up.circle.fill")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(snapshot.updateCount) mod update\(snapshot.updateCount == 1 ? "" : "s") available")
                    .font(.subheadline.weight(.medium))
                Text("Modrinth has newer versions compatible with this server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Review") {
                list.startReviewUpdates(for: connection, snapshot: snapshot)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button {
                list.dismissUpdateBanner(
                    for: connection.id,
                    snapshotCheckedAt: snapshot.checkedAt
                )
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss until the next daily update check")
            .accessibilityLabel("Dismiss update notice")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.blue.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.blue.opacity(0.3), lineWidth: 0.5)
        )
    }

    /// M8 entry point. Shown whenever a Minecraft server is detected —
    /// even bare installs have `server.properties` + `eula.txt` to edit,
    /// so no folder-presence gating.
    private var configsButton: some View {
        Button {
            list.startConfigEditor(for: connection)
        } label: {
            Label("Server Configs", systemImage: "slider.horizontal.3")
        }
        .help("Edit your server settings, plugin configs, and mod configs. Known settings get friendly editors, and every change is backed up before it saves.")
    }

    /// Export World — copies the detected world folders either to a
    /// server-side `backups/moor-world-<ISO>/` directory or to a local
    /// zip in `~/Downloads/`. Non-destructive; the active world stays
    /// in place.
    private var worldExportButton: some View {
        Button {
            list.startWorldExport(for: connection)
        } label: {
            Label("Export World", systemImage: "globe.americas.fill")
        }
        .help("Save a copy of your world to the server's backups folder or download it as a .zip to your Mac. Your live world stays exactly where it is.")
    }

    /// M9 entry point. Logs are diagnostic (reactive) rather than proactive —
    /// but common enough to warrant primary-tier placement rather than
    /// hiding in a menu.
    private var logsButton: some View {
        Button {
            list.startLogsViewer(for: connection)
        } label: {
            Label("Server Logs", systemImage: "doc.text.magnifyingglass")
        }
        .help("View your server's latest log and any crash reports. Click Refresh to pull the newest entries whenever you need them.")
    }

    @ViewBuilder
    private var modScanControl: some View {
        if let activeScan = list.activeScans[connection.id] {
            ScanProgressIndicator(
                model: activeScan,
                onOpen: { list.startScanMods(for: connection) },
                onCancel: { list.cancelScanMods(for: connection.id) }
            )
        } else {
            Button {
                list.startScanMods(for: connection)
            } label: {
                Label("Scan Mods", systemImage: "magnifyingglass.circle")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .help("Check every mod on your server to see which ones are safe to keep, which are client-only, and which have updates available. Nothing is downloaded to your Mac.")
        }
    }

    @ViewBuilder
    private var pluginScanControl: some View {
        if let activeScan = list.activePluginScans[connection.id] {
            PluginScanProgressIndicator(
                model: activeScan,
                onOpen: { list.startScanPlugins(for: connection) },
                onCancel: { list.cancelScanPlugins(for: connection.id) }
            )
        } else {
            Button {
                list.startScanPlugins(for: connection)
            } label: {
                Label("Scan Plugins", systemImage: "puzzlepiece.extension")
            }
            .help("Review the plugins installed on your server and remove any you no longer need. Removed plugins are backed up first.")
        }
    }
}

/// Lightweight inline status pill shown in place of the Scan Mods button
/// while a scan is running in the background. Goes through three layouts:
///
/// - Listing / scanning — spinner + "Scanning mods 12 / 35" + cancel.
/// - Results ready — "Scan complete — 42 mods" + "Review" button that
///   raises the full sheet.
/// - Terminal (done / failed) — brief status line + dismiss.
///
/// Binds to the live `ScanModsModel`, so progress updates reflect instantly
/// without the view model having to re-publish scalar copies.
private struct ScanProgressIndicator: View {
    @ObservedObject var model: ScanModsModel
    let onOpen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass.circle")
                .foregroundStyle(.tint)
            leading
            Spacer(minLength: 6)
            trailing
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .frame(maxWidth: 360)
    }

    @ViewBuilder
    private var leading: some View {
        switch model.phase {
        case .listing:
            ProgressView().controlSize(.small)
            Text("Listing mods…").foregroundStyle(.secondary)
        case .listFailed:
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text("Scan failed. Couldn't list mods.").foregroundStyle(.secondary)
        case .scanning(let done, let total, _):
            ProgressView().controlSize(.small)
            if total > 0 {
                Text("Scanning mods \(done) / \(total)").foregroundStyle(.secondary)
            } else {
                Text("Scanning mods…").foregroundStyle(.secondary)
            }
        case .results:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Scan complete. \(model.rows.count) mod\(model.rows.count == 1 ? "" : "s").")
                .foregroundStyle(.secondary)
        case .applying(let step, let done, let total):
            ProgressView().controlSize(.small)
            Text(applyingLabel(step: step, done: done, total: total))
                .foregroundStyle(.secondary)
        case .done(let summary):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(doneLabel(summary: summary)).foregroundStyle(.secondary)
        case .failed(let message):
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch model.phase {
        case .listing, .scanning:
            Button("Cancel", action: onCancel)
                .buttonStyle(.link)
                .font(.caption)
        case .results, .applying:
            Button("Review", action: onOpen)
                .buttonStyle(.link)
                .font(.caption)
        case .done, .failed, .listFailed:
            Button("Dismiss", action: onCancel)
                .buttonStyle(.link)
                .font(.caption)
        }
    }

    private func applyingLabel(step: ScanModsModel.ApplyStep, done: Int, total: Int) -> String {
        let detail = total > 0 ? " \(done)/\(total)" : ""
        switch step {
        case .backingUp: return "Backing up jars…\(detail)"
        case .removing: return "Removing jars…\(detail)"
        case .downloadingUpdates: return "Downloading updates…\(detail)"
        case .uploadingUpdates: return "Uploading updates…\(detail)"
        case .signalling: return "Refreshing Finder…"
        }
    }

    private func doneLabel(summary: ScanModsModel.SummaryDisplay) -> String {
        var parts: [String] = []
        if summary.removed > 0 { parts.append("\(summary.removed) removed") }
        if summary.updated > 0 { parts.append("\(summary.updated) updated") }
        if parts.isEmpty { return "Scan finished. No changes." }
        return parts.joined(separator: ", ")
    }
}

/// M7 parallel of `ScanProgressIndicator` for the plugins-folder scan.
/// Same visual shape; simpler phase set (no scanning sub-phase, no
/// updates). Kept separate from the mods version because the two models
/// have slightly different `Phase` enums and merging them would force a
/// lowest-common-denominator switch at every call site.
private struct PluginScanProgressIndicator: View {
    @ObservedObject var model: ScanPluginsModel
    let onOpen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "puzzlepiece.extension")
                .foregroundStyle(.tint)
            leading
            Spacer(minLength: 6)
            trailing
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .frame(maxWidth: 360)
    }

    @ViewBuilder
    private var leading: some View {
        switch model.phase {
        case .listing:
            ProgressView().controlSize(.small)
            Text("Listing plugins…").foregroundStyle(.secondary)
        case .listFailed:
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text("Scan failed. Couldn't list plugins.").foregroundStyle(.secondary)
        case .results:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Scan complete. \(model.rows.count) plugin\(model.rows.count == 1 ? "" : "s").")
                .foregroundStyle(.secondary)
        case .applying(let step, let done, let total):
            ProgressView().controlSize(.small)
            Text(applyingLabel(step: step, done: done, total: total))
                .foregroundStyle(.secondary)
        case .done(let summary):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            if summary.removed > 0 {
                Text("\(summary.removed) removed").foregroundStyle(.secondary)
            } else {
                Text("Scan finished. No changes.").foregroundStyle(.secondary)
            }
        case .failed(let message):
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch model.phase {
        case .listing:
            Button("Cancel", action: onCancel)
                .buttonStyle(.link).font(.caption)
        case .results, .applying:
            Button("Review", action: onOpen)
                .buttonStyle(.link).font(.caption)
        case .done, .failed, .listFailed:
            Button("Dismiss", action: onCancel)
                .buttonStyle(.link).font(.caption)
        }
    }

    private func applyingLabel(step: ScanPluginsModel.ApplyStep, done: Int, total: Int) -> String {
        let detail = total > 0 ? " \(done)/\(total)" : ""
        switch step {
        case .backingUp: return "Backing up plugins…\(detail)"
        case .removing: return "Removing plugins…\(detail)"
        case .signalling: return "Refreshing Finder…"
        }
    }
}

/// Short badge shown under the detail-view title. Picks the first enabled
/// provider that reports a badge for this connection.
struct ConnectionDetailBadgeStrip: View {
    let connection: ServerConnection
    @EnvironmentObject private var list: ConnectionListViewModel

    var body: some View {
        let _ = list.detectionVersion
        if let badge = firstBadge {
            HStack(spacing: 6) {
                Image(systemName: badge.iconSystemName)
                    .foregroundStyle(.tint)
                Text(badge.label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel(badge.accessibilityLabel ?? badge.label)
        }
    }

    @MainActor
    private var firstBadge: PluginDetailBadge? {
        for provider in MoorPluginRegistry.shared.detailSectionProviders() {
            if let badge = provider.badge(for: connection) {
                return badge
            }
        }
        return nil
    }
}
