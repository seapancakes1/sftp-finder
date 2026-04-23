import Foundation

/// Combined compatibility verdict for a single mod: Minecraft version match
/// + loader match. Drives the orange pills that surface in the modpack
/// install preview and jar upload sheet.
public struct VersionConflict: Sendable, Hashable {
    public let mc: CompatibilityChecker.MCCompatibility
    public let loader: CompatibilityChecker.LoaderCompatibility

    public init(
        mc: CompatibilityChecker.MCCompatibility,
        loader: CompatibilityChecker.LoaderCompatibility
    ) {
        self.mc = mc
        self.loader = loader
    }

    /// True when either side is a mismatch — the only states that warrant a
    /// pill. `.unknown` stays silent (we have no authoritative info).
    public var hasMismatch: Bool {
        if case .mismatch = mc { return true }
        if case .mismatch = loader { return true }
        return false
    }
}
