import Foundation

/// Cross-process registry of protected paths per connection. Written by the
/// main app (after aggregating `BulkModifyGuardProvider.protectedPaths(for:)`
/// from every enabled provider); read by both the app and the File Provider
/// extension.
///
/// The extension reads this to decide whether to intercept a delete — it never
/// invokes plugin code directly, since it doesn't link plugin modules.
public struct ProtectedPathRegistry: Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.co.later.Moor"

    private let defaults: UserDefaults

    public init(suiteName: String = ProtectedPathRegistry.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    /// Test-only initializer.
    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func setProtectedPaths(_ paths: [ProtectedPath], connectionID: UUID) {
        do {
            let data = try JSONEncoder().encode(paths)
            defaults.set(data, forKey: Self.key(connectionID))
        } catch {
            // Best-effort — protection is a safety feature, not load-bearing.
            MoorLog.plugin.error(
                "ProtectedPathRegistry.set failed: \(String(describing: error), privacy: .public)"
            )
        }
    }

    public func protectedPaths(connectionID: UUID) -> [ProtectedPath] {
        guard let data = defaults.data(forKey: Self.key(connectionID)) else { return [] }
        return (try? JSONDecoder().decode([ProtectedPath].self, from: data)) ?? []
    }

    public func clear(connectionID: UUID) {
        defaults.removeObject(forKey: Self.key(connectionID))
    }

    private static func key(_ connectionID: UUID) -> String {
        "moor.protected-paths.\(connectionID.uuidString)"
    }
}
