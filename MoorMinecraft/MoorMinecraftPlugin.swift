import Foundation
import SwiftUI
import MoorCore

/// The Minecraft plugin. Contributes Minecraft-server detection + Quick
/// Access + protected-path declarations, .mrpack drag-drop handling, client-
/// only mod detection, and version/loader matching.
///
/// Boundary of state: the plugin persists its domain-specific state in
/// `PluginStateStore` at detection time. UI surfaces (`badge`, `detailSection`)
/// and protected-path queries all read from that cache — no re-detection.
public struct MoorMinecraftPlugin: MoorPlugin,
                                   ServerTypeDetector,
                                   ConnectionDetailSectionProvider,
                                   BulkModifyGuardProvider,
                                   ConnectionDropHandler {
    public static let pluginID = "co.later.moor.minecraft"

    public let id: String = MoorMinecraftPlugin.pluginID
    public let displayName: String = "Minecraft"
    public let iconSystemName: String = "cube.fill"
    public let defaultEnabled: Bool = true

    private let detector: MinecraftServerTypeDetector
    private let stateStore: PluginStateStore
    private let protectedRegistry: ProtectedPathRegistry
    private let dropHandler: ModpackDropHandler
    private let jarsDropHandler: JarsDropHandler

    public init(
        detector: MinecraftServerTypeDetector = MinecraftServerTypeDetector(),
        stateStore: PluginStateStore = PluginStateStore(),
        protectedRegistry: ProtectedPathRegistry = ProtectedPathRegistry()
    ) {
        self.detector = detector
        self.stateStore = stateStore
        self.protectedRegistry = protectedRegistry
        self.dropHandler = ModpackDropHandler()
        self.jarsDropHandler = JarsDropHandler()
    }

    // MARK: - ServerTypeDetector

    public func detect(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> ServerTypeDetection? {
        // Manual override: when the user has pinned the Minecraft folder
        // via the picker, don't walk subfolders — just re-classify the
        // pinned path. Preserves `manuallySet: true` in the refreshed
        // detection so future calls keep honoring the pin.
        let cached = cachedDetection(for: connection)
        let detection: MinecraftDetection?
        if let cached, cached.manuallySet {
            detection = try await detector.classifyPath(
                connection: connection,
                client: client,
                rootPath: cached.rootPath,
                manuallySet: true
            )
        } else {
            detection = try await detector.detect(
                connection: connection,
                client: client,
                rootPath: rootPath
            )
        }
        guard let detection else {
            // Not a Minecraft server — clear any stale cache so the UI and the
            // extension immediately stop acting on the previous detection.
            stateStore.clear(pluginID: id, connectionID: connection.id)
            protectedRegistry.clear(connectionID: connection.id)
            return nil
        }
        try? stateStore.write(detection, pluginID: id, connectionID: connection.id)
        let paths = MinecraftProtectedPaths.paths(for: connection, detection: detection)
        protectedRegistry.setProtectedPaths(paths, connectionID: connection.id)
        MoorLog.minecraft.info(
            "Detected Minecraft server \(connection.id.uuidString, privacy: .public) (engine=\(String(describing: detection.engine), privacy: .public), folders=\(detection.existingFolders.count, privacy: .public))"
        )
        return ServerTypeDetection(
            pluginID: id,
            detectedAt: detection.detectedAt,
            label: detection.badgeLabel,
            iconSystemName: iconSystemName
        )
    }

    // MARK: - ConnectionDetailSectionProvider

    @MainActor
    public func badge(for connection: ServerConnection) -> PluginDetailBadge? {
        guard let detection = cachedDetection(for: connection) else { return nil }
        return PluginDetailBadge(
            iconSystemName: iconSystemName,
            label: detection.badgeLabel,
            accessibilityLabel: "\(detection.badgeLabel) server"
        )
    }

    @MainActor
    public func detailSection(for connection: ServerConnection) -> AnyView? {
        guard let detection = cachedDetection(for: connection) else { return nil }
        return AnyView(MinecraftDetailSection(connection: connection, detection: detection))
    }

    // MARK: - BulkModifyGuardProvider

    public func protectedPaths(for connection: ServerConnection) -> [ProtectedPath] {
        guard let detection = cachedDetection(for: connection) else { return [] }
        return MinecraftProtectedPaths.paths(for: connection, detection: detection)
    }

    // MARK: - ConnectionDropHandler

    public func canHandle(fileURLs: [URL]) -> Bool {
        // Modpack handler has priority; jars handler picks up everything
        // that's a bare jar / folder-of-jars / zip-of-jars.
        dropHandler.canHandle(fileURLs: fileURLs)
            || jarsDropHandler.canHandle(fileURLs: fileURLs)
    }

    public func resolve(fileURLs: [URL], connection: ServerConnection) -> ConnectionDropAction? {
        if let action = dropHandler.resolve(fileURLs: fileURLs, connection: connection) {
            return action
        }
        return jarsDropHandler.resolve(fileURLs: fileURLs, connection: connection)
    }

    // MARK: - Manual folder pinning

    /// Verifies a user-entered path by running the classifier exactly at
    /// `rootPath` (no subfolder walk). Returns the detection if the path
    /// meets the Minecraft heuristic, nil otherwise.
    public func verifyManualFolder(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> MinecraftDetection? {
        try await detector.classifyPath(
            connection: connection,
            client: client,
            rootPath: rootPath,
            manuallySet: true
        )
    }

    /// Persists a manually-pinned detection. Writes to `PluginStateStore`
    /// and updates `ProtectedPathRegistry` so the delete guard tracks the
    /// new location.
    public func saveManualFolder(
        connection: ServerConnection,
        detection: MinecraftDetection
    ) {
        try? stateStore.write(detection, pluginID: id, connectionID: connection.id)
        let paths = MinecraftProtectedPaths.paths(for: connection, detection: detection)
        protectedRegistry.setProtectedPaths(paths, connectionID: connection.id)
    }

    /// Persists a manually-pinned detection even when the path didn't pass
    /// the verify heuristic — for users whose server is in an incomplete
    /// state (no `eula.txt` yet, empty `mods/`). The saved detection has
    /// an empty folder set + unknown engine; Quick Access buttons won't
    /// have targets, but the pin still holds.
    public func forceManualFolder(connection: ServerConnection, rootPath: String) {
        let detection = MinecraftDetection(
            connectionID: connection.id,
            detectedAt: Date(),
            engine: nil,
            existingFolders: [],
            rootPath: rootPath,
            manuallySet: true
        )
        saveManualFolder(connection: connection, detection: detection)
    }

    // MARK: - Internals

    private func cachedDetection(for connection: ServerConnection) -> MinecraftDetection? {
        stateStore.read(MinecraftDetection.self, pluginID: id, connectionID: connection.id)
    }
}
