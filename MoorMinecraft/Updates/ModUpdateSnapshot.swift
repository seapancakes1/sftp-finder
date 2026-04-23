import Foundation

/// Result of a background update check for one connection's mods
/// folder. Written to `PluginStateStore` so the sidebar + detail views
/// can read it on every body evaluation without redoing network work.
///
/// `.outdated(age)` semantics live on the consumer — this struct just
/// records when the check ran and what it found. A 24h throttle keeps
/// re-checks quiet; bump `minRecheckInterval` to change.
public struct ModUpdateSnapshot: Codable, Sendable, Hashable {
    /// Minimum gap between background checks for the same connection.
    /// Matches the M10 "daily" cadence without being exactly 24h so
    /// app launches that happen near the boundary still trigger.
    public static let minRecheckInterval: TimeInterval = 22 * 60 * 60

    public let connectionID: UUID
    public let checkedAt: Date
    /// Remote paths of jars that have a newer Modrinth-compatible
    /// version than what's installed. Count is `updatedFiles.count`.
    public let updatedFiles: [String]
    /// True when the check ran to completion. When false, we can
    /// still display the last known counts but the data is stale
    /// and a retry should be scheduled on next launch.
    public let succeeded: Bool
    /// Human-facing error message when `!succeeded`. Never surfaced
    /// in the sidebar badge — only in the detail view when the user
    /// explicitly asks (not in M10; reserved).
    public let errorMessage: String?

    public init(
        connectionID: UUID,
        checkedAt: Date,
        updatedFiles: [String],
        succeeded: Bool,
        errorMessage: String? = nil
    ) {
        self.connectionID = connectionID
        self.checkedAt = checkedAt
        self.updatedFiles = updatedFiles
        self.succeeded = succeeded
        self.errorMessage = errorMessage
    }

    /// Convenience: count of mods with updates. The UI reads this.
    public var updateCount: Int { updatedFiles.count }

    /// True when this snapshot is older than `minRecheckInterval` and
    /// should be replaced by a fresh check on next launch.
    public func isStale(now: Date = Date()) -> Bool {
        now.timeIntervalSince(checkedAt) >= Self.minRecheckInterval
    }
}
