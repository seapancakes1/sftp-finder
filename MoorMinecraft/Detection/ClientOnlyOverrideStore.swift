import Foundation
import MoorCore

/// Per-connection set of SHA-1 hashes the user has explicitly marked
/// as "acceptable on the server" despite Moor's classifier flagging
/// them as client-only. Persists via `PluginStateStore` so overrides
/// survive app relaunches and cross-process reads from the File
/// Provider extension.
///
/// Keyed by SHA-1 (not filename) so renaming or re-uploading the same
/// bytes keeps the override intact. Flipping the override back to
/// "flagged" is a single-call operation — `setOverridden(_:sha1:false)`.
///
/// Scope decision — per connection, not global: accepting a mod as
/// server-safe on one server shouldn't silently bless it everywhere.
/// A user might intentionally run a mod that's normally client-only
/// on one specific server (e.g., a mod that IS usable server-side in
/// their particular modpack setup).
public struct ClientOnlyOverrideStore: Sendable {
    public static let pluginID = "\(MoorMinecraftPlugin.pluginID).clientOnlyOverrides"

    /// Persisted payload. Only the SHA-1 set matters; the connection
    /// ID is implicit (derived from the `PluginStateStore` key).
    public struct Payload: Codable, Sendable, Hashable {
        public var sha1s: Set<String>

        public init(sha1s: Set<String> = []) {
            self.sha1s = sha1s
        }
    }

    private let stateStore: PluginStateStore

    public init(stateStore: PluginStateStore = PluginStateStore()) {
        self.stateStore = stateStore
    }

    /// True when the user has explicitly accepted this SHA-1 as server-
    /// safe for this connection. Callers use this to override a
    /// `.clientOnly` classification at display time.
    public func isOverridden(sha1: String, connectionID: UUID) -> Bool {
        read(connectionID: connectionID).sha1s.contains(sha1.lowercased())
    }

    /// Toggle the override for a specific jar. `true` adds; `false`
    /// removes so the mod goes back to the classifier's normal flag.
    public func setOverridden(
        _ value: Bool,
        sha1: String,
        connectionID: UUID
    ) {
        var payload = read(connectionID: connectionID)
        let normalized = sha1.lowercased()
        if value {
            payload.sha1s.insert(normalized)
        } else {
            payload.sha1s.remove(normalized)
        }
        try? stateStore.write(payload, pluginID: Self.pluginID, connectionID: connectionID)
    }

    /// Clear every override for a connection. Used when the connection
    /// is deleted so nothing lingers.
    public func clearAll(connectionID: UUID) {
        try? stateStore.write(
            Payload(),
            pluginID: Self.pluginID,
            connectionID: connectionID
        )
    }

    private func read(connectionID: UUID) -> Payload {
        stateStore.read(
            Payload.self,
            pluginID: Self.pluginID,
            connectionID: connectionID
        ) ?? Payload()
    }
}
