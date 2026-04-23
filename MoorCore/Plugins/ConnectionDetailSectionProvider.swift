import Foundation
import SwiftUI

/// Plugin contract for injecting UI into `ConnectionDetailView` and for
/// supplying the short badge that appears in the sidebar and title area.
///
/// Both methods run on `@MainActor`; implementations typically read cached
/// detection state from `PluginStateStore` and render synchronously.
///
/// Returning `nil` means "nothing to show for this connection" — common when
/// the plugin is disabled or the connection hasn't been detected as matching
/// this plugin's domain.
public protocol ConnectionDetailSectionProvider: MoorPlugin {
    @MainActor func badge(for connection: ServerConnection) -> PluginDetailBadge?
    @MainActor func detailSection(for connection: ServerConnection) -> AnyView?
}

public struct PluginDetailBadge: Sendable, Hashable {
    public let iconSystemName: String
    /// Short label for title-area display — e.g. "Minecraft · Fabric".
    public let label: String
    /// Accessibility label; falls back to `label` when nil.
    public let accessibilityLabel: String?

    public init(iconSystemName: String, label: String, accessibilityLabel: String? = nil) {
        self.iconSystemName = iconSystemName
        self.label = label
        self.accessibilityLabel = accessibilityLabel
    }
}
