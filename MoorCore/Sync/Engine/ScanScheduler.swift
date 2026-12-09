import Foundation

/// Decides which directories to re-list, and when.
///
/// SFTP and FTP can't push change notifications, and File Provider never
/// re-enumerates a materialized folder on its own, so polling is the only
/// way remote changes reach Finder. Traversing a materialized folder in
/// Finder doesn't call the extension either. So "the user is looking at
/// this" has to be inferred from activity the extension does see:
/// enumerations, downloads, uploads, renames and deletes in a folder,
/// explicit refreshes.
///
/// Tiers (all intervals measured from the last scan):
/// - **hot**: activity within `hotWindow`, in the folder or its parent (the
///   user is likely to open a subfolder next, and browsing one in Finder
///   doesn't reach the extension). Starts at `hotBaseInterval` and backs
///   off ×1.5 per unchanged scan up to `hotMaxInterval`. Any detected
///   change or new activity resets the backoff.
/// - **warm**: activity within `warmWindow`. Every `warmInterval`.
/// - **cold**: everything else that's tracked (materialized). Every
///   `coldInterval`.
/// - **forced**: an explicit refresh. Runs on the next tick, even while the
///   server is offline.
///
/// When a server is offline only one directory per server is scanned, and
/// only when its probe comes due (exponential backoff). That keeps an
/// unreachable host from soaking up connection attempts.
///
/// Pure value type with no clock of its own, so it's fully unit-testable.
public struct ScanScheduler: Sendable {
    public struct Policy: Sendable, Equatable {
        public var hotWindow: TimeInterval = 120
        public var warmWindow: TimeInterval = 30 * 60
        public var hotBaseInterval: TimeInterval = 4
        public var hotBackoffFactor: Double = 1.5
        public var hotMaxInterval: TimeInterval = 20
        public var warmInterval: TimeInterval = 45
        public var coldInterval: TimeInterval = 5 * 60
        public var offlineProbeBase: TimeInterval = 10
        public var offlineProbeMax: TimeInterval = 120

        public init() {}
    }

    struct Entry: Sendable, Equatable {
        var serverID: UUID
        var lastScan: Date?
        /// Last scan that produced a listing (`lastScan` counts failures too).
        var lastListed: Date?
        var lastActivity: Date?
        var unchangedStreak: Int = 0
        var forced = false
        /// The folder's parent, when known: its activity makes this one hot.
        var parentRowID: Int64?
    }

    struct ServerBackoff: Sendable, Equatable {
        var failures: Int
        var nextProbe: Date
    }

    public let policy: Policy
    private(set) var entries: [Int64: Entry] = [:]
    private var offline: [UUID: ServerBackoff] = [:]

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    // MARK: - Tracking

    public var trackedRowIDs: Set<Int64> { Set(entries.keys) }

    public func isTracked(_ rowID: Int64) -> Bool { entries[rowID] != nil }

    public func serverID(of rowID: Int64) -> UUID? { entries[rowID]?.serverID }

    public func trackedCount(for serverID: UUID) -> Int {
        entries.values.reduce(0) { $0 + ($1.serverID == serverID ? 1 : 0) }
    }

    /// Starts polling a directory, if it isn't tracked yet.
    public mutating func track(rowID: Int64, serverID: UUID) {
        if entries[rowID] == nil {
            entries[rowID] = Entry(serverID: serverID)
        }
    }

    /// Records a scan the engine did anyway (e.g. while enumerating), so the
    /// next poll is pushed back instead of repeating it.
    public mutating func track(rowID: Int64, serverID: UUID, scannedAt date: Date) {
        track(rowID: rowID, serverID: serverID)
        entries[rowID]?.lastScan = date
        if date != .distantPast { entries[rowID]?.lastListed = date }
    }

    /// Restores what an earlier process knew about a folder: its last scan
    /// and the user's last activity in it, which set its tier.
    public mutating func track(rowID: Int64, serverID: UUID, scannedAt date: Date?, activeAt: Date?) {
        track(rowID: rowID, serverID: serverID)
        if let date {
            entries[rowID]?.lastScan = date
            entries[rowID]?.lastListed = date
        }
        if let activeAt, entries[rowID]?.lastActivity.map({ $0 < activeAt }) ?? true {
            entries[rowID]?.lastActivity = activeAt
        }
    }

    /// Records a tracked folder's parent (see the hot tier).
    public mutating func setParent(_ parentRowID: Int64?, of rowID: Int64) {
        entries[rowID]?.parentRowID = parentRowID
    }

    public mutating func untrack(rowID: Int64) {
        entries.removeValue(forKey: rowID)
    }

    public mutating func untrackServer(_ serverID: UUID) {
        entries = entries.filter { $0.value.serverID != serverID }
        offline.removeValue(forKey: serverID)
    }

    /// Keeps only `keep` plus directories active within the hot window, since
    /// a folder that was just enumerated may not be in the system's
    /// materialized set yet.
    public mutating func retain(_ keep: Set<Int64>, at now: Date) {
        entries = entries.filter { rowID, entry in
            if keep.contains(rowID) { return true }
            guard let active = entry.lastActivity else { return false }
            return now.timeIntervalSince(active) < policy.hotWindow
        }
    }

    // MARK: - Signals

    public mutating func noteActivity(rowID: Int64, serverID: UUID, at now: Date) {
        track(rowID: rowID, serverID: serverID)
        entries[rowID]?.lastActivity = now
        entries[rowID]?.unchangedStreak = 0
    }

    public mutating func requestImmediate(rowID: Int64, serverID: UUID, at now: Date) {
        noteActivity(rowID: rowID, serverID: serverID, at: now)
        entries[rowID]?.forced = true
    }

    public mutating func recordScan(rowID: Int64, at now: Date, changed: Bool) {
        guard entries[rowID] != nil else { return }
        entries[rowID]?.lastScan = now
        entries[rowID]?.lastListed = now
        entries[rowID]?.forced = false
        if changed {
            entries[rowID]?.unchangedStreak = 0
        } else {
            entries[rowID]?.unchangedStreak += 1
        }
    }

    /// A scan failed before producing a listing. It counts as a scan for
    /// spacing, so a failing folder isn't retried every tick.
    public mutating func recordFailedScan(rowID: Int64, at now: Date) {
        guard entries[rowID] != nil else { return }
        entries[rowID]?.lastScan = now
        entries[rowID]?.forced = false
    }

    public mutating func recordServerOffline(_ serverID: UUID, at now: Date) {
        let failures = (offline[serverID]?.failures ?? 0) + 1
        let delay = min(policy.offlineProbeBase * pow(2, Double(failures - 1)), policy.offlineProbeMax)
        offline[serverID] = ServerBackoff(failures: failures, nextProbe: now.addingTimeInterval(delay))
    }

    public mutating func recordServerOnline(_ serverID: UUID) {
        offline.removeValue(forKey: serverID)
    }

    public func isOffline(_ serverID: UUID) -> Bool { offline[serverID] != nil }

    /// Whether any folder saw activity within the hot window, or has a
    /// forced scan waiting.
    public func hasHotActivity(at now: Date) -> Bool {
        entries.values.contains { entry in
            entry.forced || entry.lastActivity.map { now.timeIntervalSince($0) < policy.hotWindow } ?? false
        }
    }

    /// When the earliest tracked folder comes due (now or in the past if
    /// one is overdue), honouring offline backoff; nil when nothing is
    /// tracked. Tiers are judged as of `now`, so a folder about to cool
    /// down is reported early, never late.
    public func nextScanDate(at now: Date) -> Date? {
        var earliest: Date?
        for entry in entries.values {
            var due = dueDate(for: entry, at: now)
            if let backoff = offline[entry.serverID], !entry.forced {
                due = max(due, backoff.nextProbe)
            }
            earliest = min(earliest ?? due, due)
        }
        return earliest
    }

    /// Folders whose last listing is too old to vouch for: the poll that
    /// was due didn't produce a listing within `max(grace, interval)` of
    /// coming due. Folders never listed aren't included (nothing of theirs
    /// is on disk to be stale).
    ///
    /// - Parameter notBefore: Don't count lateness before this (when the
    ///   process started): a folder restored from the index gets a chance to
    ///   be polled before it counts as overdue.
    public func overdueRowIDs(at now: Date, notBefore: Date, grace: TimeInterval) -> [Int64] {
        entries.compactMap { rowID, entry in
            guard let listed = entry.lastListed else { return nil }
            let interval = tierInterval(for: entry, at: now)
            let lateSince = max(listed.addingTimeInterval(interval), notBefore)
            return now.timeIntervalSince(lateSince) > max(grace, interval) ? rowID : nil
        }.sorted()
    }

    // MARK: - Planning

    func interval(for entry: Entry, at now: Date) -> TimeInterval {
        if entry.forced || entry.lastScan == nil { return 0 }
        return tierInterval(for: entry, at: now)
    }

    /// The folder's polling interval by tier, ignoring forced scans.
    func tierInterval(for entry: Entry, at now: Date) -> TimeInterval {
        let age = entry.lastActivity.map { now.timeIntervalSince($0) } ?? .infinity
        let parentAge = entry.parentRowID.flatMap { entries[$0]?.lastActivity }.map { now.timeIntervalSince($0) } ?? .infinity
        if age < policy.hotWindow || parentAge < policy.hotWindow {
            let grown = policy.hotBaseInterval * pow(policy.hotBackoffFactor, Double(entry.unchangedStreak))
            return min(grown, policy.hotMaxInterval)
        }
        if age < policy.warmWindow { return policy.warmInterval }
        return policy.coldInterval
    }

    func dueDate(for entry: Entry, at now: Date) -> Date {
        guard let last = entry.lastScan, !entry.forced else { return .distantPast }
        return last.addingTimeInterval(interval(for: entry, at: now))
    }

    /// Directories to scan now, grouped by server, most urgent first.
    /// Servers in `busy` already have a scan running and are skipped.
    public func dueScans(at now: Date, maxPerServer: Int, excluding busy: Set<UUID> = []) -> [UUID: [Int64]] {
        var byServer: [UUID: [(rowID: Int64, forced: Bool, due: Date)]] = [:]
        for (rowID, entry) in entries where !busy.contains(entry.serverID) {
            let due = dueDate(for: entry, at: now)
            guard due <= now else { continue }
            byServer[entry.serverID, default: []].append((rowID, entry.forced, due))
        }
        var result: [UUID: [Int64]] = [:]
        for (serverID, candidates) in byServer {
            let ordered = candidates.sorted {
                if $0.forced != $1.forced { return $0.forced }
                if $0.due != $1.due { return $0.due < $1.due }
                return $0.rowID < $1.rowID
            }
            if let backoff = offline[serverID] {
                // One probe at a time. A forced scan (explicit refresh) may
                // probe early; otherwise wait for the backoff.
                guard let first = ordered.first, first.forced || backoff.nextProbe <= now else { continue }
                result[serverID] = [first.rowID]
            } else {
                result[serverID] = ordered.prefix(max(1, maxPerServer)).map(\.rowID)
            }
        }
        return result
    }
}
