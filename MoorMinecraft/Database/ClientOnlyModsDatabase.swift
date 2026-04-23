import Foundation
import MoorCore

/// In-memory lookup index over the bundled `ClientOnlyMods.json` database.
/// Loaded once per process; lookups are pure function calls.
///
/// Matching strategies:
/// - `match(sha1:)` — exact SHA-1 match against any entry's known hashes.
///   Highest confidence; the spec's Strategy 4 "curated bundled database."
/// - `match(filename:)` — filename-prefix match via `ModFilenameMatcher`.
///   Medium confidence; catches newer releases of a known mod that post-date
///   our seeding run.
public struct ClientOnlyModsDatabase: Sendable {
    /// The JSON wrapper on disk. Versioned so future schema changes can
    /// migrate without a breaking redecode.
    struct File: Codable, Sendable {
        let version: Int
        let entries: [ClientOnlyModEntry]
    }

    public let entries: [ClientOnlyModEntry]
    private let bySHA1: [String: ClientOnlyModEntry]
    private let byFilenamePrefix: [String: ClientOnlyModEntry]

    public init(entries: [ClientOnlyModEntry]) {
        self.entries = entries
        var sha: [String: ClientOnlyModEntry] = [:]
        var prefix: [String: ClientOnlyModEntry] = [:]
        for entry in entries {
            for hash in entry.knownSHA1Hashes {
                sha[hash.lowercased()] = entry
            }
            for raw in entry.filenamePrefixes where !raw.isEmpty {
                prefix[raw.lowercased()] = entry
            }
        }
        self.bySHA1 = sha
        self.byFilenamePrefix = prefix
    }

    public var entryCount: Int { entries.count }

    public func match(sha1 hex: String) -> ClientOnlyModEntry? {
        bySHA1[hex.lowercased()]
    }

    public func match(filename: String) -> ClientOnlyModEntry? {
        let parsed = ModFilenameMatcher.parse(filename)
        guard !parsed.prefix.isEmpty else { return nil }
        return byFilenamePrefix[parsed.prefix.lowercased()]
    }

    // MARK: - Bundled loading

    public enum LoadError: Error, Equatable {
        case resourceMissing
        case decodeFailed
    }

    /// Eager singleton loaded from the MoorMinecraft bundle. Falls back to an
    /// empty database if the JSON resource is missing or malformed — the
    /// detector's other strategies still work.
    public static let shared: ClientOnlyModsDatabase = {
        (try? loadBundled()) ?? ClientOnlyModsDatabase(entries: [])
    }()

    public static func loadBundled() throws -> ClientOnlyModsDatabase {
        let bundle = Bundle(for: _BundleToken.self)
        guard let url = bundle.url(forResource: "ClientOnlyMods", withExtension: "json") else {
            throw LoadError.resourceMissing
        }
        return try load(contentsOf: url)
    }

    public static func load(contentsOf url: URL) throws -> ClientOnlyModsDatabase {
        let data = try Data(contentsOf: url)
        return try load(data: data)
    }

    public static func load(data: Data) throws -> ClientOnlyModsDatabase {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let file = try decoder.decode(File.self, from: data)
            return ClientOnlyModsDatabase(entries: file.entries)
        } catch {
            throw LoadError.decodeFailed
        }
    }
}

private final class _BundleToken {}
