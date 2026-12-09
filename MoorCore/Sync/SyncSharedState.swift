import Foundation

/// State shared between the app and the File Provider extension through the
/// App Group. Each key is per server, so the extension instances for
/// different domains never overwrite each other's entries.
///
/// - Status: written by the extension, read by the app.
/// - Rescan requests and credential revisions: written by the app, read by
///   the extension. The app then signals the domain's working set, which
///   wakes the extension and makes it read them.
/// - Heartbeats: written by each extension instance (per domain), read by
///   the app to wake an extension the system ended while it had folders to
///   keep fresh.
public enum SyncSharedState {
    private static let statusPrefix = "moor.sync.status."
    private static let heartbeatPrefix = "moor.sync.heartbeat."
    private static let configurationRevisionKey = "moor.sync.configuration-revision"
    private static let rescanPrefix = "moor.sync.rescan."
    private static let credentialPrefix = "moor.sync.credentials."
    private static let signInRejectionPrefix = "moor.sync.signin-rejected."
    private static let cleanupPrefix = "moor.sync.temporary-cleanups."

    // MARK: Status

    public static func publish(_ status: ServerSyncStatus, for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        do {
            let data = try JSONEncoder().encode(status)
            defaults.set(data, forKey: statusPrefix + serverID.uuidString)
        } catch {
            MoorLog.fileProvider.error("Couldn't encode sync status: \(String(describing: error), privacy: .public)")
        }
    }

    public static func status(for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) -> ServerSyncStatus? {
        guard let data = defaults.data(forKey: statusPrefix + serverID.uuidString) else { return nil }
        return try? JSONDecoder().decode(ServerSyncStatus.self, from: data)
    }

    // MARK: Heartbeats

    public struct Heartbeat: Codable, Equatable, Sendable {
        /// When the instance last reported in. `.distantPast` once it has
        /// been ended (it says so on the way out).
        public var aliveAt: Date
        /// Folders the instance keeps fresh. With none, there's no reason
        /// to wake it.
        public var watchedFolders: Int
        /// When its next poll is due; nil from older builds, or when
        /// nothing is tracked.
        public var nextScanAt: Date?
        /// Item identifiers whose downloads the app should evict, because
        /// the extension can't vouch for them (`SyncEngine.lockTargets`).
        /// nil from older builds.
        public var lockTargets: [String]?
        /// When this run of extension processes began: carried over while
        /// one process follows another within `continuityWindow` (the
        /// system ends idle extensions within seconds), reset after a
        /// longer gap such as sleep. nil from older builds.
        public var runningSince: Date?
        /// When the beat was written, also for the final one (whose
        /// `aliveAt` is `.distantPast`). nil from older builds.
        public var writtenAt: Date?

        public static let continuityWindow: TimeInterval = 120

        public init(
            aliveAt: Date, watchedFolders: Int, nextScanAt: Date? = nil, lockTargets: [String]? = nil,
            runningSince: Date? = nil, writtenAt: Date? = nil
        ) {
            self.aliveAt = aliveAt
            self.watchedFolders = watchedFolders
            self.nextScanAt = nextScanAt
            self.lockTargets = lockTargets
            self.runningSince = runningSince
            self.writtenAt = writtenAt
        }

        /// `runningSince` for a process starting at `now` after this beat.
        public func runningSince(forProcessStartingAt now: Date) -> Date {
            guard let runningSince, let writtenAt,
                  now.timeIntervalSince(writtenAt) <= Self.continuityWindow,
                  runningSince <= now else { return now }
            return runningSince
        }

        public var hasEnded: Bool { aliveAt == .distantPast }

        /// Whether the app should wake this instance: it has folders to
        /// watch, isn't running (ended, or silent past `staleAfter`), and a
        /// poll is due. Heartbeats from older builds carry no due date and
        /// count as due.
        public func needsWake(at now: Date, staleAfter: TimeInterval) -> Bool {
            guard watchedFolders > 0 else { return false }
            let running = !hasEnded && now.timeIntervalSince(aliveAt) <= staleAfter
            guard !running else { return false }
            return (nextScanAt ?? .distantPast) <= now
        }
    }

    public static func publishHeartbeat(
        domainID: String,
        watchedFolders: Int,
        nextScanAt: Date? = nil,
        lockTargets: [String]? = nil,
        runningSince: Date? = nil,
        at date: Date = Date(),
        writtenAt: Date = Date(),
        defaults: UserDefaults = AppGroup.defaults
    ) {
        let beat = Heartbeat(aliveAt: date, watchedFolders: watchedFolders, nextScanAt: nextScanAt, lockTargets: lockTargets,
                             runningSince: runningSince, writtenAt: writtenAt)
        if let data = try? JSONEncoder().encode(beat) {
            defaults.set(data, forKey: heartbeatPrefix + domainID)
        }
    }

    public static func heartbeat(domainID: String, defaults: UserDefaults = AppGroup.defaults) -> Heartbeat? {
        guard let data = defaults.data(forKey: heartbeatPrefix + domainID) else { return nil }
        return try? JSONDecoder().decode(Heartbeat.self, from: data)
    }

    // MARK: Rescan requests

    public struct RescanRequest: Codable, Equatable, Sendable {
        public var requestedAt: Date
        /// Remote folders to rescan; empty means every watched folder.
        public var paths: [String]
    }

    /// Records a rescan request. Requests made within two minutes of each
    /// other merge: paths accumulate, and a whole-server request absorbs them.
    public static func requestRescan(serverID: UUID, path: String?, at date: Date = Date(), defaults: UserDefaults = AppGroup.defaults) {
        let existing = rescanRequest(for: serverID, defaults: defaults)
        let recent = existing.map { date.timeIntervalSince($0.requestedAt) < 120 } ?? false
        var paths: [String] = []
        if let path {
            if recent, let existing {
                // An empty list is a pending whole-server rescan; keep it.
                paths = existing.paths.isEmpty ? [] : existing.paths
                if !paths.isEmpty && !paths.contains(path) { paths.append(path) }
            } else {
                paths = [path]
            }
        }
        let request = RescanRequest(requestedAt: date, paths: Array(paths.suffix(32)))
        if let data = try? JSONEncoder().encode(request) {
            defaults.set(data, forKey: rescanPrefix + serverID.uuidString)
        }
    }

    public static func rescanRequest(for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) -> RescanRequest? {
        guard let data = defaults.data(forKey: rescanPrefix + serverID.uuidString) else { return nil }
        return try? JSONDecoder().decode(RescanRequest.self, from: data)
    }

    // MARK: Credential revisions

    /// Bumped by the app whenever a server's password or key changes, so the
    /// extension rebuilds its sessions (credentials live in the Keychain and
    /// aren't part of the connection record).
    public static func bumpCredentialRevision(serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        let key = credentialPrefix + serverID.uuidString
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
        bumpConfigurationRevision(defaults: defaults)
    }

    // MARK: Configuration revision

    /// Bumped whenever the saved connections or any credentials change, so
    /// the extension rereads its configuration only when there's something
    /// new (it's asked often: every working-set enumeration).
    public static func bumpConfigurationRevision(defaults: UserDefaults = AppGroup.defaults) {
        defaults.set(defaults.integer(forKey: configurationRevisionKey) + 1, forKey: configurationRevisionKey)
    }

    public static func configurationRevision(defaults: UserDefaults = AppGroup.defaults) -> Int {
        defaults.integer(forKey: configurationRevisionKey)
    }

    public static func credentialRevision(serverID: UUID, defaults: UserDefaults = AppGroup.defaults) -> Int {
        defaults.integer(forKey: credentialPrefix + serverID.uuidString)
    }

    // MARK: Sign-in rejections

    /// The last time the server itself rejected a login, written by the
    /// extension. A new extension process (they're relaunched often) waits
    /// out the rest of the sign-in cooldown instead of trying again.
    public struct SignInRejection: Codable, Equatable, Sendable {
        public struct HostKey: Codable, Equatable, Sendable {
            public var expected: String
            public var actual: String
        }

        public var at: Date
        /// The settings the login was tried with; a record from other
        /// settings (e.g. a new password) doesn't count.
        public var settingsFingerprint: String
        public var message: String
        /// Set when the server's host key didn't match.
        public var hostKey: HostKey?

        /// nil for errors that aren't sign-in rejections.
        public init?(_ error: RemoteError, at: Date, settingsFingerprint: String) {
            switch error {
            case .authenticationFailed(let message):
                self.message = message
                self.hostKey = nil
            case .hostKeyMismatch(let expected, let actual):
                self.message = ""
                self.hostKey = HostKey(expected: expected, actual: actual)
            default:
                return nil
            }
            self.at = at
            self.settingsFingerprint = settingsFingerprint
        }

        public var error: RemoteError {
            if let hostKey { return .hostKeyMismatch(expected: hostKey.expected, actual: hostKey.actual) }
            return .authenticationFailed(message)
        }
    }

    public static func recordSignInRejection(_ rejection: SignInRejection, for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        if let data = try? JSONEncoder().encode(rejection) {
            defaults.set(data, forKey: signInRejectionPrefix + serverID.uuidString)
        }
    }

    public static func signInRejection(for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) -> SignInRejection? {
        guard let data = defaults.data(forKey: signInRejectionPrefix + serverID.uuidString) else { return nil }
        return try? JSONDecoder().decode(SignInRejection.self, from: data)
    }

    // MARK: Temporary cleanups

    /// Upload temporaries still to be removed from a server, written by the
    /// extension (`TemporaryCleanupRetrying`).
    public static func setPendingCleanups(_ cleanups: [PendingTemporaryCleanup], for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        let key = cleanupPrefix + serverID.uuidString
        if cleanups.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(cleanups) {
            defaults.set(data, forKey: key)
        }
    }

    public static func pendingCleanups(for serverID: UUID, defaults: UserDefaults = AppGroup.defaults) -> [PendingTemporaryCleanup] {
        guard let data = defaults.data(forKey: cleanupPrefix + serverID.uuidString) else { return [] }
        return (try? JSONDecoder().decode([PendingTemporaryCleanup].self, from: data)) ?? []
    }

    /// Removes everything stored for a server (called when it's deleted).
    public static func clear(serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        for prefix in [statusPrefix, rescanPrefix, credentialPrefix, signInRejectionPrefix, cleanupPrefix] {
            defaults.removeObject(forKey: prefix + serverID.uuidString)
        }
    }
}
