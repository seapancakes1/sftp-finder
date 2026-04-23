import Foundation

/// Plugin contract for recognizing the "kind" of a connected server (e.g. a
/// Minecraft server, a WordPress host). Detectors run in the main app after a
/// successful connection test; their `detect(...)` implementation is given a
/// live, authenticated `RemoteFileClient` and the configured root path.
///
/// Returning `nil` means "this plugin can't classify this server" — the app
/// continues with other detectors and may leave the connection unclassified.
public protocol ServerTypeDetector: MoorPlugin {
    func detect(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> ServerTypeDetection?
}

/// Common-shape detection result. Plugins encode their own rich payload into
/// `PluginStateStore` separately; this type is what the registry hands back to
/// UI layers that only need a label + icon for display.
public struct ServerTypeDetection: Sendable, Codable, Hashable {
    public let pluginID: String
    public let detectedAt: Date
    /// Short human-readable label — e.g. "Minecraft · Fabric".
    public let label: String
    /// SF Symbol name for badges.
    public let iconSystemName: String

    public init(pluginID: String, detectedAt: Date = Date(), label: String, iconSystemName: String) {
        self.pluginID = pluginID
        self.detectedAt = detectedAt
        self.label = label
        self.iconSystemName = iconSystemName
    }
}
