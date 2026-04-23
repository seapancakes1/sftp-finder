import Foundation

/// Plugin-specific payload written to `PluginStateStore` after a Minecraft
/// server is detected. Holds everything the UI and the protected-path logic
/// need without a second server round-trip.
public struct MinecraftDetection: Codable, Sendable, Hashable {
    /// Current schema version written by fresh detections. Bump this
    /// whenever the classifier learns something new whose absence in
    /// older cached blobs would mislead the UI (e.g. M5's added MC +
    /// loader version fields, M6's launcher-script fallback).
    /// `ConnectionListViewModel.refresh()` kicks off a background re-
    /// detection for any cache below this version on app boot.
    public static let currentSchemaVersion: Int = 2

    public let connectionID: UUID
    public let detectedAt: Date
    public let engine: Engine?
    /// Subset of standard Minecraft top-level folders that actually exist.
    public let existingFolders: Set<MinecraftFolder>
    /// The remote root path that was probed — typically `connection.defaultRemotePath`
    /// or `/`. Used to construct protected-path absolute paths without re-resolving.
    public let rootPath: String
    /// When true, the user explicitly pinned `rootPath` via the manual-folder
    /// picker. Auto-detection (triggered after Test Connection) still runs
    /// but only classifies the pinned path — it doesn't search subfolders
    /// or override the user's choice.
    public let manuallySet: Bool
    /// Minecraft version extracted from the server jar filename, e.g.
    /// `"1.20.1"`. `nil` when the engine's jar name doesn't encode it
    /// (Fabric) or when nothing at root matched the expected patterns.
    public let minecraftVersion: String?
    /// Loader version extracted from the server jar filename (Forge /
    /// NeoForge only; Fabric/Paper/Spigot/Vanilla leave this `nil`).
    public let loaderVersion: String?
    /// Schema version of the classifier that wrote this blob. Old blobs
    /// default to `1` via `decodeIfPresent`. Fresh writes carry
    /// `Self.currentSchemaVersion`.
    public let schemaVersion: Int

    public init(
        connectionID: UUID,
        detectedAt: Date,
        engine: Engine?,
        existingFolders: Set<MinecraftFolder>,
        rootPath: String,
        manuallySet: Bool = false,
        minecraftVersion: String? = nil,
        loaderVersion: String? = nil,
        schemaVersion: Int = MinecraftDetection.currentSchemaVersion
    ) {
        self.connectionID = connectionID
        self.detectedAt = detectedAt
        self.engine = engine
        self.existingFolders = existingFolders
        self.rootPath = rootPath
        self.manuallySet = manuallySet
        self.minecraftVersion = minecraftVersion
        self.loaderVersion = loaderVersion
        self.schemaVersion = schemaVersion
    }

    // Custom decoder so older cached blobs (pre-M4.5, no manuallySet / no
    // version keys / no schemaVersion) still decode cleanly.
    private enum CodingKeys: String, CodingKey {
        case connectionID, detectedAt, engine, existingFolders, rootPath, manuallySet
        case minecraftVersion, loaderVersion, schemaVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.connectionID = try c.decode(UUID.self, forKey: .connectionID)
        self.detectedAt = try c.decode(Date.self, forKey: .detectedAt)
        self.engine = try c.decodeIfPresent(Engine.self, forKey: .engine)
        self.existingFolders = try c.decode(Set<MinecraftFolder>.self, forKey: .existingFolders)
        self.rootPath = try c.decode(String.self, forKey: .rootPath)
        self.manuallySet = try c.decodeIfPresent(Bool.self, forKey: .manuallySet) ?? false
        self.minecraftVersion = try c.decodeIfPresent(String.self, forKey: .minecraftVersion)
        self.loaderVersion = try c.decodeIfPresent(String.self, forKey: .loaderVersion)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }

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

    /// One-line display of the loader + version, e.g. `"Forge 47.1.0"` or
    /// `"Fabric"` when version unknown. `nil` when engine itself is unknown.
    public var loaderDisplay: String? {
        guard let engine else { return nil }
        if let version = loaderVersion, !version.isEmpty {
            return "\(engine.displayName) \(version)"
        }
        return engine.displayName
    }
}
