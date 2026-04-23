import Foundation

/// Base protocol for every optional feature module shipped inside Moor.
///
/// "Plugins" in Moor are compiled-in Swift modules that register with
/// `MoorPluginRegistry` at app launch and contribute to specific extension
/// points (presets, server-type detection, drop handling, etc.) via
/// purpose-specific protocols that refine this one.
///
/// Named "plugin" rather than "extension" on purpose — Moor already has a
/// real Apple `NSExtension`-based target (`FileProviderExtension`), and
/// re-using that word for our in-process feature modules would conflate two
/// genuinely different things.
public protocol MoorPlugin: Sendable {
    /// Reverse-DNS identifier, e.g. "co.later.moor.minecraft". Stable across
    /// versions; used as the key for the user-facing enable/disable flag.
    var id: String { get }

    /// Shown in the Settings → Plugins list.
    var displayName: String { get }

    /// SF Symbol used as the plugin's icon in the Settings list.
    var iconSystemName: String { get }

    /// Default enabled state when the user has never explicitly set a value.
    var defaultEnabled: Bool { get }
}
