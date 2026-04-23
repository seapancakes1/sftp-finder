import Foundation

/// In-memory cache of classification + update-lookup results for the
/// jars in a server's `mods/` folder. Keyed by `(filename, size)` so a
/// rescan can skip the SFTP stream-hash + Modrinth lookup when the
/// jar hasn't changed. Shared between interactive scans (`ScanModsModel`)
/// and background checks (`ModUpdateChecker`) so consecutive runs
/// against the same connection converge on the same answer without
/// re-spending API quota.
///
/// Key choice rationale:
///   - SHA-1 would be the airtight key, but getting SHA-1 requires
///     streaming the jar — exactly the work we want to skip.
///   - `(filename, size)` collisions are rare for real-world mod jars:
///     mod authors almost never re-release a jar at the SAME filename
///     with DIFFERENT bytes but the IDENTICAL byte-count. We accept the
///     one-in-a-billion false positive to save one-in-a-billion SFTP
///     reads.
///
/// TTL defaults to 30 minutes so a long-running app picks up Modrinth
/// updates within a reasonable window without burning API calls on
/// every sheet open.
public actor ScanResultCache {
    public struct Key: Hashable, Sendable {
        public let filename: String
        public let size: Int64

        public init(filename: String, size: Int64) {
            self.filename = filename
            self.size = size
        }
    }

    public struct CachedResult: Sendable {
        /// SHA-1 at the time the entry was cached. Kept alongside the
        /// classification so the client-only override store (keyed by
        /// SHA-1) can be looked up on a cache hit without re-hashing.
        public let sha1: String
        public let classification: ClientModClassification
        public let latestVersion: LatestVersionInfo?
        public let cachedAt: Date

        public init(
            sha1: String,
            classification: ClientModClassification,
            latestVersion: LatestVersionInfo?,
            cachedAt: Date
        ) {
            self.sha1 = sha1
            self.classification = classification
            self.latestVersion = latestVersion
            self.cachedAt = cachedAt
        }
    }

    /// Denormalized Modrinth-update info stored alongside the
    /// classification. Keeping this struct inside the cache module
    /// avoids cross-importing `ScanModsModel.LatestVersionInfo` (which
    /// is in the Moor app target, not MoorMinecraft).
    public struct LatestVersionInfo: Sendable, Equatable, Hashable {
        public let versionName: String
        public let versionID: String
        public let filename: String
        public let downloadURL: URL
        public let sha512: String

        public init(
            versionName: String,
            versionID: String,
            filename: String,
            downloadURL: URL,
            sha512: String
        ) {
            self.versionName = versionName
            self.versionID = versionID
            self.filename = filename
            self.downloadURL = downloadURL
            self.sha512 = sha512
        }
    }

    /// Default time-to-live. Shorter than URLCache's 1h so a stale
    /// Modrinth project-versions response doesn't linger past the
    /// point where users would reasonably expect re-checks.
    public static let defaultTTL: TimeInterval = 30 * 60

    private let ttl: TimeInterval
    private var entries: [Key: CachedResult] = [:]

    public init(ttl: TimeInterval = ScanResultCache.defaultTTL) {
        self.ttl = ttl
    }

    public func get(_ key: Key, now: Date = Date()) -> CachedResult? {
        guard let hit = entries[key] else { return nil }
        if now.timeIntervalSince(hit.cachedAt) > ttl {
            entries.removeValue(forKey: key)
            return nil
        }
        return hit
    }

    public func set(_ key: Key, _ result: CachedResult) {
        entries[key] = result
    }

    /// Evict a single entry — invoked after an update writes new bytes
    /// under a new filename, making the prior cache key stale.
    public func remove(_ key: Key) {
        entries.removeValue(forKey: key)
    }

    /// Drop every entry. Used by a "Force Rescan" path should we ever
    /// add one. Tests also use it between cases.
    public func clear() {
        entries.removeAll()
    }

    public var count: Int { entries.count }
}
