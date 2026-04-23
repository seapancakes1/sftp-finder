import Foundation
import SwiftUI
import MoorCore

/// The Minecraft plugin. Contributes Add-Connection presets (M1), Minecraft-
/// server detection + Quick Access + protected-path declarations (M2), and in
/// later phases .mrpack drag-drop handling and client-only mod detection.
///
/// Boundary of state: the plugin persists its domain-specific state in
/// `PluginStateStore` at detection time. UI surfaces (`badge`, `detailSection`)
/// and protected-path queries all read from that cache — no re-detection.
public struct MoorMinecraftPlugin: MoorPlugin,
                                   ConnectionPresetProvider,
                                   ServerTypeDetector,
                                   ConnectionDetailSectionProvider,
                                   BulkModifyGuardProvider,
                                   ConnectionDropHandler {
    public static let pluginID = "co.later.moor.minecraft"

    public let id: String = MoorMinecraftPlugin.pluginID
    public let displayName: String = "Minecraft"
    public let iconSystemName: String = "cube.fill"
    public let defaultEnabled: Bool = true

    private let cachedPresets: [ConnectionPreset]
    private let detector: MinecraftServerTypeDetector
    private let stateStore: PluginStateStore
    private let protectedRegistry: ProtectedPathRegistry
    private let dropHandler: ModpackDropHandler
    private let jarsDropHandler: JarsDropHandler

    public init(
        presets: [ConnectionPreset]? = nil,
        detector: MinecraftServerTypeDetector = MinecraftServerTypeDetector(),
        stateStore: PluginStateStore = PluginStateStore(),
        protectedRegistry: ProtectedPathRegistry = ProtectedPathRegistry()
    ) {
        if let presets {
            self.cachedPresets = presets
        } else {
            do {
                self.cachedPresets = try HostPresetLoader.load()
            } catch {
                MoorLog.minecraft.error(
                    "Failed to load bundled Minecraft host presets: \(String(describing: error), privacy: .public)"
                )
                self.cachedPresets = []
            }
        }
        self.detector = detector
        self.stateStore = stateStore
        self.protectedRegistry = protectedRegistry
        self.dropHandler = ModpackDropHandler()
        self.jarsDropHandler = JarsDropHandler()
    }

    // MARK: - ConnectionPresetProvider

    public func presets() -> [ConnectionPreset] {
        cachedPresets
    }

    // MARK: - ServerTypeDetector

    public func detect(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> ServerTypeDetection? {
        guard let detection = try await detector.detect(
            connection: connection,
            client: client,
            rootPath: rootPath
        ) else {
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

    // MARK: - Internals

    private func cachedDetection(for connection: ServerConnection) -> MinecraftDetection? {
        stateStore.read(MinecraftDetection.self, pluginID: id, connectionID: connection.id)
    }
}
