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
            Button {
                list.startScanMods(for: connection)
            } label: {
                Label("Scan for client-only mods…", systemImage: "magnifyingglass.circle")
            }
            .help("Download and classify every jar in this server's mods folder, then offer to remove the flagged ones.")
            Spacer()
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
