import Foundation

/// Plugin contract for declaring which remote paths deserve destructive-action
/// protection (a confirmation dialog rather than a silent delete).
///
/// Providers are queried from the main app at detection time; their returned
/// paths are aggregated into `ProtectedPathRegistry`, which is the surface the
/// File Provider extension reads from. Extension code never calls into plugins
/// directly — by design, since the extension doesn't link `MoorMinecraft` or
/// any other plugin module.
public protocol BulkModifyGuardProvider: MoorPlugin {
    func protectedPaths(for connection: ServerConnection) -> [ProtectedPath]
}

/// A single remote path the plugin wants guarded from deletion.
///
/// `path` is a normalized absolute POSIX path on the remote server (no trailing
/// slash, no `.`/`..` segments). Match semantics:
/// - exact: delete of `path` itself
/// - descendant: delete of any `path/...` child folder whose removal would
///   take out the protected directory's contents
///
/// See `ProtectedPathMatcher`.
public struct ProtectedPath: Sendable, Codable, Hashable {
    public let connectionID: UUID
    public let pluginID: String
    public let path: String
    /// User-facing short name — e.g. "World Data".
    public let humanName: String
    /// Explanation shown in the confirmation dialog — e.g. "Contains all player
    /// saves, inventories, and world state."
    public let reason: String
    /// When `true`, the dialog requires the user to type `delete <humanName>`
    /// verbatim before enabling the destructive button.
    public let requiresTypedConfirmation: Bool

    public init(
        connectionID: UUID,
        pluginID: String,
        path: String,
        humanName: String,
        reason: String,
        requiresTypedConfirmation: Bool
    ) {
        self.connectionID = connectionID
        self.pluginID = pluginID
        self.path = path
        self.humanName = humanName
        self.reason = reason
        self.requiresTypedConfirmation = requiresTypedConfirmation
    }
}
