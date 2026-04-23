import Foundation

/// Per-plugin, per-connection state persistence. Backed by the Moor App Group
/// `UserDefaults` suite so both the main app and the File Provider extension
/// can read (extension is read-only in practice — writes happen from the app
/// after detection or a user action).
///
/// Each plugin owns its own state shape. `PluginStateStore` just moves
/// `Encodable`/`Decodable` blobs in and out under deterministic keys.
public struct PluginStateStore: Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.co.later.Moor"

    private let defaults: UserDefaults

    public init(suiteName: String = PluginStateStore.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    /// Test-only initializer.
    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func write<T: Encodable>(
        _ value: T,
        pluginID: String,
        connectionID: UUID
    ) throws {
        let data = try JSONEncoder().encode(value)
        defaults.set(data, forKey: Self.key(pluginID: pluginID, connectionID: connectionID))
    }

    public func read<T: Decodable>(
        _ type: T.Type,
        pluginID: String,
        connectionID: UUID
    ) -> T? {
        guard let data = defaults.data(forKey: Self.key(pluginID: pluginID, connectionID: connectionID)) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    public func clear(pluginID: String, connectionID: UUID) {
        defaults.removeObject(forKey: Self.key(pluginID: pluginID, connectionID: connectionID))
    }

    /// Removes every plugin's state for a given connection. Called when a
    /// connection is deleted from Moor so stale detection blobs don't linger.
    public func clearAll(connectionID: UUID) {
        // Keys are shaped "moor.plugin.state.<pluginID>.<connectionID.uuidString>".
        // The pluginID component is arbitrary (reverse-DNS with dots inside), so
        // match by the "starts with our namespace AND ends with this UUID" pair
        // rather than by a single prefix.
        let suffix = "." + connectionID.uuidString
        let prefix = Self.storageNamespace
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(prefix) && key.hasSuffix(suffix) {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Key shaping

    private static let storageNamespace = "moor.plugin.state."

    private static func key(pluginID: String, connectionID: UUID) -> String {
        "\(storageNamespace)\(pluginID).\(connectionID.uuidString)"
    }
}
