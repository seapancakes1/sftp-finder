import Foundation
import MoorCore

/// Pure-function checker for Minecraft version + loader compatibility
/// between a detected server and a Modrinth-described mod. Static by
/// design — no I/O, no state.
public struct CompatibilityChecker: Sendable {
    public enum MCCompatibility: Sendable, Equatable, Hashable {
        case compatible
        case mismatch(serverVersion: String, modVersions: [String])
        case unknown
    }

    public enum LoaderCompatibility: Sendable, Equatable, Hashable {
        case compatible
        case mismatch(serverLoader: String, modLoaders: [String])
        case unknown
    }

    // MARK: - Minecraft version

    /// Matches by `major.minor` — server `1.20.1` is compatible with any mod
    /// version declaring `1.20`, `1.20.1`, `1.20.2`, etc. Exact-patch equality
    /// would throw too many false positives; most modders don't re-release
    /// for every point update.
    ///
    /// Returns `.unknown` when either side has no info we can reason about:
    /// missing server version, empty mod-version list, or versions that
    /// don't parse as `<digits>.<digits>[.<digits>]` (snapshots like
    /// `23w07a`, pre-releases, etc.).
    public static func checkMinecraft(
        serverVersion: String?,
        modVersions: [String]
    ) -> MCCompatibility {
        guard let serverVersion, !serverVersion.isEmpty else { return .unknown }
        guard !modVersions.isEmpty else { return .unknown }
        guard let serverMajorMinor = majorMinor(of: serverVersion) else { return .unknown }

        var sawParseable = false
        for modVersion in modVersions {
            guard let modMajorMinor = majorMinor(of: modVersion) else { continue }
            sawParseable = true
            if modMajorMinor == serverMajorMinor { return .compatible }
        }
        guard sawParseable else { return .unknown }
        return .mismatch(serverVersion: serverVersion, modVersions: modVersions)
    }

    /// Returns `"1.20"` from `"1.20.1"` / `"1.20"` / `"1.20-pre1"`. Nil when
    /// not at least `<digits>.<digits>`.
    public static func majorMinor(of version: String) -> String? {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        guard let match = Self.majorMinorPattern.firstMatch(
            in: trimmed,
            options: [],
            range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        ) else { return nil }
        guard let range = Range(match.range(at: 1), in: trimmed) else { return nil }
        return String(trimmed[range])
    }

    private static let majorMinorPattern = StaticRegex.compile(
        #"^(\d+\.\d+)(?:[.\-].*)?$"#
    )

    // MARK: - Loader

    /// Compatible when the server's loader canonical name (`"fabric"`,
    /// `"forge"`, `"neoforge"`, `"quilt"`) appears in `modLoaders`
    /// (case-insensitive). Special case: Quilt loader accepts Fabric mods,
    /// so Quilt⇄Fabric is treated as symmetric compatibility to avoid
    /// flooding a Quilt server's install with bogus warnings.
    ///
    /// `.unknown` when the server engine isn't classified OR `modLoaders`
    /// is empty.
    public static func checkLoader(
        serverLoader: MinecraftDetection.Engine?,
        modLoaders: [String]
    ) -> LoaderCompatibility {
        guard let engine = serverLoader else { return .unknown }
        guard !modLoaders.isEmpty else { return .unknown }
        guard let canonical = canonicalize(engine) else { return .unknown }
        let lowered = modLoaders.map { $0.lowercased() }
        if lowered.contains(canonical) { return .compatible }
        // Quilt-on-Fabric: Quilt's loader runs Fabric mods. A Fabric server
        // can run Quilt-targeted mods too when the user has installed
        // compatible loader shims; treat as compatible.
        if canonical == "fabric" && lowered.contains("quilt") { return .compatible }
        if canonical == "quilt" && lowered.contains("fabric") { return .compatible }
        return .mismatch(serverLoader: canonical, modLoaders: lowered)
    }

    /// Maps the `MinecraftDetection.Engine` enum to the canonical
    /// lowercased loader name Modrinth uses in `version.loaders[]`.
    /// `paper`, `spigot`, `vanilla` servers aren't mod loaders — return
    /// nil; checkLoader returns `.unknown` for them.
    public static func canonicalize(_ engine: MinecraftDetection.Engine) -> String? {
        switch engine {
        case .fabric: return "fabric"
        case .forge: return "forge"
        case .neoforge: return "neoforge"
        case .paper, .spigot, .vanilla: return nil
        }
    }
}
