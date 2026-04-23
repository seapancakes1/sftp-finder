import Foundation

/// Decides whether a Modrinth `VersionResponse` is eligible to be
/// suggested as an update for the installed jar. Distinct from
/// `CompatibilityChecker` — that one is intentionally fuzzy (major.minor
/// MC match, Quilt⇄Fabric crossover) because it drives informational
/// warning pills on modpack install / jar upload, where false-positive
/// warnings are worse than false-negatives.
///
/// Update suggestions are a different bar: we're actively proposing to
/// replace the user's installed jar with a newer one. If the new jar
/// isn't truly compatible, the server breaks. So this rule is strict:
///
///   1. The server's cached `minecraftVersion` must appear VERBATIM in
///      `version.gameVersions`. `"1.20"` won't match `"1.20.1"` — mods
///      frequently have a version for each MC patch release.
///   2. The server's detected loader must appear VERBATIM in
///      `version.loaders` (case-insensitive). No Quilt⇄Fabric crossover,
///      no forge⇄neoforge shim matching. If the user intentionally
///      runs cross-loader mods, they should update them manually, not
///      via the background checker.
///   3. The server must actually have a known MC version + loader.
///      When either is nil, we refuse to suggest anything — a "best
///      guess" update that's wrong is worse than no update suggestion.
public enum UpdateEligibility {
    /// Canonical loaders recognized by the strict match. Mirrors the
    /// raw values Modrinth uses in a version's `loaders` array.
    public static let knownLoaders: Set<String> = [
        "fabric", "quilt", "forge", "neoforge"
    ]

    public static func isEligible(
        gameVersions: [String],
        loaders: [String],
        serverMinecraftVersion: String?,
        serverEngine: MinecraftDetection.Engine?
    ) -> Bool {
        guard let serverMC = serverMinecraftVersion, !serverMC.isEmpty else { return false }
        guard let engine = serverEngine else { return false }
        let canonicalLoader = canonicalLoaderName(for: engine)
        guard let canonicalLoader else { return false }

        // Strict MC match — server's full version string must be in the
        // mod's declared `game_versions`.
        guard gameVersions.contains(where: { $0 == serverMC }) else { return false }

        // Strict loader match — server's canonical loader name must
        // appear in the mod's declared `loaders` (case-insensitive).
        let normalizedLoaders = loaders.map { $0.lowercased() }
        guard normalizedLoaders.contains(canonicalLoader) else { return false }

        return true
    }

    /// Maps a server engine to its Modrinth loader string. Paper / Spigot
    /// / Vanilla aren't returned because Modrinth's mod ecosystem is
    /// loader-specific (Fabric / Forge / NeoForge / Quilt). A server
    /// running Paper + Bukkit plugins isn't a target for mod updates
    /// at all.
    public static func canonicalLoaderName(
        for engine: MinecraftDetection.Engine
    ) -> String? {
        switch engine {
        case .fabric: return "fabric"
        case .forge: return "forge"
        case .neoforge: return "neoforge"
        case .paper, .spigot, .vanilla: return nil
        }
    }
}
