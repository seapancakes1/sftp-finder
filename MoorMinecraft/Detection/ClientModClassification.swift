import Foundation

/// The detector's verdict on a single jar — whether it'll work on a server
/// and where the verdict came from. UI surfaces render the `Side` as a
/// colored badge and the `Source` as an attribution line ("Source: Modrinth
/// API — marked unsupported", etc.) so users can judge confidence.
public struct ClientModClassification: Sendable, Hashable {
    public enum Side: String, Sendable, Hashable {
        /// Confirmed to work on a Minecraft server (or presumed to — e.g.
        /// fabric.mod.json says `"server"` or `"*"`).
        case serverSafe
        /// Confirmed client-only. Uploading to a server will cause a crash
        /// or silent no-op at load time.
        case clientOnly
        /// No strategy could classify — default action is "keep, flag as
        /// uncertain" rather than remove/upload.
        case unknown
    }

    public enum Source: Sendable, Hashable {
        /// Matched the bundled curated database.
        case bundledDatabase(entry: ClientOnlyModEntry, matchedBy: MatchKey)
        /// `fabric.mod.json` declares `environment` = `"client"` / `"server"` / `"*"`.
        case fabricMetadata(environment: String)
        /// `mods.toml` / `neoforge.mods.toml` declares `side`.
        case forgeMetadata(side: String)
        /// Modrinth's `/v2/version_file/{sha1}` responded with a project
        /// whose `server_side` field settles the question.
        case modrinthAPI(summary: ProjectSummary)
        /// The target install path lives under a folder that's client-only
        /// by Minecraft convention (`shaderpacks/`, `resourcepacks/`, …).
        /// Stronger signal than the DB for shader/resource packs, which
        /// often aren't `.jar` files and don't show up in mod-focused
        /// Modrinth lists.
        case pathConvention(folder: String)
        /// No signal from any strategy.
        case noSignal
    }

    public enum MatchKey: String, Sendable, Hashable {
        case sha1
        case filenamePrefix
    }

    public let side: Side
    public let source: Source

    public init(side: Side, source: Source) {
        self.side = side
        self.source = source
    }

    /// Human-readable "Source: X — reason" line for UI.
    public var attributionString: String {
        switch source {
        case .bundledDatabase(let entry, let key):
            switch key {
            case .sha1:
                return "Source: Moor database (matched \(entry.title) by file hash)"
            case .filenamePrefix:
                return "Source: Moor database (matched \(entry.title) by filename)"
            }
        case .fabricMetadata(let environment):
            return "Source: fabric.mod.json (environment: \(environment))"
        case .forgeMetadata(let side):
            return "Source: mods.toml (side: \(side))"
        case .modrinthAPI(let summary):
            return "Matched on Modrinth as \(summary.title ?? summary.slug ?? summary.projectID). Server side: \(summary.serverSide)."
        case .pathConvention(let folder):
            return "The \(folder) folder is client-only by Minecraft convention."
        case .noSignal:
            return "No signal found. Moor can't classify this one."
        }
    }

    /// "High confidence" classifications are ones Moor is willing to
    /// default to a destructive default for (e.g. pre-selecting a jar for
    /// removal in the Scan sheet). SHA-1-based DB match, the Modrinth API,
    /// and the shaderpacks/resourcepacks path convention all qualify;
    /// filename-prefix and metadata-only do not.
    public var isHighConfidence: Bool {
        switch source {
        case .bundledDatabase(_, .sha1), .modrinthAPI, .pathConvention: return true
        case .bundledDatabase(_, .filenamePrefix), .fabricMetadata, .forgeMetadata, .noSignal: return false
        }
    }
}

/// Shared helper: is the given target install path rooted at a folder that's
/// always client-only on a Minecraft server? Used by the modpack preview
/// cross-check to flag shader packs / resource packs regardless of whether
/// they're in the bundled DB.
public enum ClientOnlyFolderConvention {
    /// Folders whose contents are only meaningful to a Minecraft client.
    /// Matching is case-insensitive; trailing slash handled.
    public static let clientOnlyFolderNames: [String] = [
        "shaderpacks",
        "shaderpack",       // typo-tolerant singular
        "resourcepacks",
        "texturepacks"      // legacy (pre-1.7) name
    ]

    /// Returns the matching folder name if `remotePath` is rooted at a
    /// known client-only folder; nil otherwise.
    public static func match(path: String) -> String? {
        let normalized = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: "/", omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? ""
        return clientOnlyFolderNames.first(where: { $0 == normalized })
    }
}
