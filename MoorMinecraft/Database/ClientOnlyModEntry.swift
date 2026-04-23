import Foundation

/// A single entry in the bundled client-only mod database. Each entry
/// represents a Modrinth project flagged as `server_side: "unsupported"` —
/// i.e. a mod that only runs on a Minecraft client and would crash or no-op
/// when installed on a dedicated server.
///
/// Entries are produced by `ClientOnlyModsSeederTests.test_seedFromLiveModrinth`
/// against live Modrinth data and committed to the repo. The app never
/// fabricates entries; the seeder is the only writer.
public struct ClientOnlyModEntry: Codable, Sendable, Hashable {
    /// Modrinth project identifier — the short opaque ID like `"AANobbMI"`.
    public let projectID: String
    /// Human-readable slug, e.g. `"sodium"`.
    public let slug: String
    /// Display title from Modrinth.
    public let title: String
    /// Lowercase hex SHA-1 of each known distribution file for the project.
    /// Primary match key — exact per-file identity. Empty array is legal
    /// (a newly published mod with no known versions yet falls back to
    /// filename-prefix matching).
    public let knownSHA1Hashes: [String]
    /// Filename prefixes (from `ModFilenameMatcher.parse(filename).prefix`,
    /// lowercased) for each known distribution filename. Used as a fallback
    /// when the SHA-1 isn't in `knownSHA1Hashes`.
    public let filenamePrefixes: [String]
    /// When the seeder produced this entry. Purely informational; mostly
    /// helps the team know the DB is fresh.
    public let lastUpdated: Date

    public init(
        projectID: String,
        slug: String,
        title: String,
        knownSHA1Hashes: [String],
        filenamePrefixes: [String],
        lastUpdated: Date
    ) {
        self.projectID = projectID
        self.slug = slug
        self.title = title
        self.knownSHA1Hashes = knownSHA1Hashes
        self.filenamePrefixes = filenamePrefixes
        self.lastUpdated = lastUpdated
    }
}
