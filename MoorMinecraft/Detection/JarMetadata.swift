import Foundation

/// What `JarInspector` pulls out of a `.jar` — enough for the detector to
/// classify client-vs-server, plus mod-id reporting for future phases
/// (M5 uses this to match `game_versions` / `loaders` against the server's
/// configuration).
public struct JarMetadata: Sendable, Hashable {
    public enum Loader: String, Sendable, Hashable {
        case fabric
        case forge
        case neoforge
        /// No recognized loader manifest inside the jar. Either a very old
        /// mod, a misnamed non-mod jar, or something we don't yet support.
        case unknown
    }

    public let loader: Loader

    /// Fabric `environment` — `"client"`, `"server"`, or `"*"`. Missing when
    /// the jar either isn't Fabric or didn't set the field. Per Fabric's
    /// spec, a missing value means `"*"`, but we keep the distinction so
    /// the detector can show "unknown" rather than assuming.
    public let fabricEnvironment: String?
    public let fabricModIDs: [String]

    /// Forge / NeoForge `side`. Values seen in the wild: `"CLIENT"`,
    /// `"SERVER"`, `"BOTH"`. Missing when `mods.toml` doesn't specify —
    /// which is actually the common case for well-written cross-side mods.
    public let forgeSide: String?
    public let forgeModIDs: [String]

    public let filename: String
    public let fileSize: Int64

    public init(
        loader: Loader,
        fabricEnvironment: String? = nil,
        fabricModIDs: [String] = [],
        forgeSide: String? = nil,
        forgeModIDs: [String] = [],
        filename: String,
        fileSize: Int64
    ) {
        self.loader = loader
        self.fabricEnvironment = fabricEnvironment
        self.fabricModIDs = fabricModIDs
        self.forgeSide = forgeSide
        self.forgeModIDs = forgeModIDs
        self.filename = filename
        self.fileSize = fileSize
    }
}

public enum JarInspectorError: Error, Equatable {
    case openFailed(String)
    case readFailed(String)
}
