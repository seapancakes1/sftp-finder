import Foundation

/// Plugin-specific payload written to `PluginStateStore` after a Minecraft
/// server is detected. Holds everything the UI and the protected-path logic
/// need without a second server round-trip.
public struct MinecraftDetection: Codable, Sendable, Hashable {
    public let connectionID: UUID
    public let detectedAt: Date
    public let engine: Engine?
    /// Subset of standard Minecraft top-level folders that actually exist.
    public let existingFolders: Set<MinecraftFolder>
    /// The remote root path that was probed — typically `connection.defaultRemotePath`
    /// or `/`. Used to construct protected-path absolute paths without re-resolving.
    public let rootPath: String

    public enum Engine: String, Codable, Sendable, Hashable, CaseIterable {
        case vanilla
        case fabric
        case forge
        case neoforge
        case paper
        case spigot

        public var displayName: String {
            switch self {
            case .vanilla: return "Vanilla"
            case .fabric: return "Fabric"
            case .forge: return "Forge"
            case .neoforge: return "NeoForge"
            case .paper: return "Paper"
            case .spigot: return "Spigot"
            }
        }
    }

    public enum MinecraftFolder: String, Codable, Sendable, Hashable, CaseIterable {
        case mods
        case plugins
        case world
        case worldNether = "world_nether"
        case worldTheEnd = "world_the_end"
        case config

        public var systemImageName: String {
            switch self {
            case .mods: return "shippingbox.fill"
            case .plugins: return "puzzlepiece.extension.fill"
            case .world: return "globe.americas.fill"
            case .worldNether: return "flame.fill"
            case .worldTheEnd: return "moon.stars.fill"
            case .config: return "slider.horizontal.3"
            }
        }

        public var displayName: String {
            switch self {
            case .mods: return "Mods"
            case .plugins: return "Plugins"
            case .world: return "World"
            case .worldNether: return "World (Nether)"
            case .worldTheEnd: return "World (End)"
            case .config: return "Config"
            }
        }
    }

    /// Short "Minecraft · <Engine>" style label for badges. Omits the engine
    /// suffix when unknown.
    public var badgeLabel: String {
        if let engine = engine {
            return "Minecraft · \(engine.displayName)"
        }
        return "Minecraft"
    }
}
