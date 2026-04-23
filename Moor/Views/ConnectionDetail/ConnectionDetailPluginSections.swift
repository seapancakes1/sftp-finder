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

    private var hasMinecraftDetection: Bool {
        PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        ) != nil
    }

    private var minecraftActions: some View {
        HStack(spacing: 10) {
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
                .help("Stream-hash each jar in the mods folder, identify it via Modrinth + Moor's bundled list, and check for available updates. No jars are saved to your machine.")
            }
            Menu {
                Button {
                    list.startManualMCFolder(for: connection)
                } label: {
                    Label("Set Minecraft folder…", systemImage: "folder.badge.gearshape")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More Minecraft options")
            Spacer()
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
            Text("Scan failed — couldn't list mods").foregroundStyle(.secondary)
        case .scanning(let done, let total, _):
            ProgressView().controlSize(.small)
            if total > 0 {
                Text("Scanning mods \(done) / \(total)").foregroundStyle(.secondary)
            } else {
                Text("Scanning mods…").foregroundStyle(.secondary)
            }
        case .results:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Scan complete — \(model.rows.count) mod\(model.rows.count == 1 ? "" : "s")")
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
        if parts.isEmpty { return "Scan finished — no changes" }
        return parts.joined(separator: ", ")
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
