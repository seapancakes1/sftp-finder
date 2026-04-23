import Foundation
import MoorCore

/// Produces the protected-path list for a detected Minecraft server. Called
/// from `MoorMinecraftPlugin.protectedPaths(for:)`, which is invoked at
/// detection time to populate `ProtectedPathRegistry`.
enum MinecraftProtectedPaths {
    static func paths(for connection: ServerConnection, detection: MinecraftDetection) -> [ProtectedPath] {
        let root = detection.rootPath
        var paths: [ProtectedPath] = []

        func append(
            folder: MinecraftDetection.MinecraftFolder,
            humanName: String,
            reason: String,
            requiresTypedConfirmation: Bool
        ) {
            guard detection.existingFolders.contains(folder) else { return }
            paths.append(ProtectedPath(
                connectionID: connection.id,
                pluginID: MoorMinecraftPlugin.pluginID,
                path: absolutePath(folder.rawValue, under: root),
                humanName: humanName,
                reason: reason,
                requiresTypedConfirmation: requiresTypedConfirmation
            ))
        }

        append(
            folder: .world,
            humanName: "World",
            reason: "All player saves, inventories, builds, and world state live in this folder.",
            requiresTypedConfirmation: true
        )
        append(
            folder: .worldNether,
            humanName: "World (Nether)",
            reason: "Nether dimension state, builds, and player progress.",
            requiresTypedConfirmation: true
        )
        append(
            folder: .worldTheEnd,
            humanName: "World (End)",
            reason: "End dimension state and player progress.",
            requiresTypedConfirmation: true
        )
        append(
            folder: .config,
            humanName: "Config",
            reason: "Mod and plugin configuration. Deleting will reset every mod to default settings.",
            requiresTypedConfirmation: false
        )

        return paths
    }

    private static func absolutePath(_ name: String, under root: String) -> String {
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        if normalizedRoot.isEmpty { return "/\(name)" }
        return "\(normalizedRoot)/\(name)"
    }
}
