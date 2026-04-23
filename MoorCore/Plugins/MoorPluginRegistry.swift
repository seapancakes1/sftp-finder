import Foundation
import os

/// Process-wide registry of installed `MoorPlugin`s. The main app registers
/// every compiled-in plugin once during `MoorApp.init()`; each feature-facing
/// lookup (preset providers, future server-type detectors, etc.) calls
/// through here.
///
/// Thread-safe via `OSAllocatedUnfairLock`; callers can be on any actor.
public final class MoorPluginRegistry: @unchecked Sendable {
    public static let shared = MoorPluginRegistry()

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let enabledStore: PluginEnabledStore

    private struct State {
        var plugins: [String: any MoorPlugin] = [:]
        /// Preserves registration order for stable iteration (Settings list,
        /// preset picker section order).
        var order: [String] = []
    }

    public init(enabledStore: PluginEnabledStore = PluginEnabledStore()) {
        self.enabledStore = enabledStore
    }

    /// Registers a plugin. Idempotent on `id` — re-registering replaces the
    /// previous instance (useful for tests; not expected in production).
    ///
    /// Also persists the plugin's `defaultEnabled` into `PluginEnabledStore`
    /// the first time it's seen, so other processes (notably the File Provider
    /// extension) can read a reliable enable flag without knowing the default.
    public func register(_ plugin: any MoorPlugin) {
        enabledStore.ensureDefault(enabled: plugin.defaultEnabled, pluginID: plugin.id)
        state.withLock { s in
            if s.plugins[plugin.id] == nil {
                s.order.append(plugin.id)
            }
            s.plugins[plugin.id] = plugin
        }
    }

    public func unregister(pluginID: String) {
        state.withLock { s in
            s.plugins.removeValue(forKey: pluginID)
            s.order.removeAll { $0 == pluginID }
        }
    }

    /// All registered plugins in registration order.
    public func allPlugins() -> [any MoorPlugin] {
        state.withLock { s in s.order.compactMap { s.plugins[$0] } }
    }

    public func plugin(withID id: String) -> (any MoorPlugin)? {
        state.withLock { s in s.plugins[id] }
    }

    public func isEnabled(_ plugin: any MoorPlugin) -> Bool {
        enabledStore.isEnabled(pluginID: plugin.id, default: plugin.defaultEnabled)
    }

    public func setEnabled(_ enabled: Bool, for plugin: any MoorPlugin) {
        enabledStore.setEnabled(enabled, pluginID: plugin.id)
    }

    // MARK: - Typed extension points

    /// All enabled preset providers. Disabled plugins are filtered out here so
    /// each call site doesn't have to re-check the toggle.
    public func presetProviders() -> [any ConnectionPresetProvider] {
        allPlugins().compactMap { plugin -> (any ConnectionPresetProvider)? in
            guard let provider = plugin as? any ConnectionPresetProvider else { return nil }
            guard isEnabled(provider) else { return nil }
            return provider
        }
    }

    public func serverTypeDetectors() -> [any ServerTypeDetector] {
        allPlugins().compactMap { plugin -> (any ServerTypeDetector)? in
            guard let detector = plugin as? any ServerTypeDetector else { return nil }
            guard isEnabled(detector) else { return nil }
            return detector
        }
    }

    public func detailSectionProviders() -> [any ConnectionDetailSectionProvider] {
        allPlugins().compactMap { plugin -> (any ConnectionDetailSectionProvider)? in
            guard let provider = plugin as? any ConnectionDetailSectionProvider else { return nil }
            guard isEnabled(provider) else { return nil }
            return provider
        }
    }

    public func bulkModifyGuardProviders() -> [any BulkModifyGuardProvider] {
        allPlugins().compactMap { plugin -> (any BulkModifyGuardProvider)? in
            guard let provider = plugin as? any BulkModifyGuardProvider else { return nil }
            guard isEnabled(provider) else { return nil }
            return provider
        }
    }

    public func connectionDropHandlers() -> [any ConnectionDropHandler] {
        allPlugins().compactMap { plugin -> (any ConnectionDropHandler)? in
            guard let handler = plugin as? any ConnectionDropHandler else { return nil }
            guard isEnabled(handler) else { return nil }
            return handler
        }
    }
}
