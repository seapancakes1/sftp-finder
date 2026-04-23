import Foundation

/// Shared on/off toggles for every registered `MoorPlugin`. Backed by the
/// Moor App Group's UserDefaults suite so the main app and (in future) the
/// File Provider extension see the same state without another keychain
/// round-trip.
///
/// Callers pass the plugin's `defaultEnabled` as the fallback so a plugin that
/// the user has never explicitly toggled still reports its intended default.
public struct PluginEnabledStore: Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.co.later.Moor"

    private let defaults: UserDefaults

    public init(suiteName: String = PluginEnabledStore.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    /// Test-only initializer.
    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func isEnabled(pluginID: String, default defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: Self.key(pluginID)) != nil else {
            return defaultValue
        }
        return defaults.bool(forKey: Self.key(pluginID))
    }

    public func setEnabled(_ enabled: Bool, pluginID: String) {
        defaults.set(enabled, forKey: Self.key(pluginID))
    }

    /// Writes `enabled` as the stored value only when no explicit value has
    /// been set yet. Lets `MoorPluginRegistry` persist each plugin's default
    /// on first registration, so the extension (which doesn't know the
    /// plugin's `defaultEnabled`) can read a reliable flag.
    public func ensureDefault(enabled: Bool, pluginID: String) {
        if defaults.object(forKey: Self.key(pluginID)) == nil {
            defaults.set(enabled, forKey: Self.key(pluginID))
        }
    }

    public func clear(pluginID: String) {
        defaults.removeObject(forKey: Self.key(pluginID))
    }

    private static func key(_ pluginID: String) -> String {
        "moor.plugin.\(pluginID).enabled"
    }
}
