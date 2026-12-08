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
        public var aliveAt: Date
        /// Folders the instance keeps fresh. With none, there's no reason
        /// to wake it.
        public var watchedFolders: Int

        public init(aliveAt: Date, watchedFolders: Int) {
            self.aliveAt = aliveAt
            self.watchedFolders = watchedFolders
        }
    }

    public static func publishHeartbeat(
        domainID: String,
        watchedFolders: Int,
        at date: Date = Date(),
        defaults: UserDefaults = AppGroup.defaults
    ) {
        if let data = try? JSONEncoder().encode(Heartbeat(aliveAt: date, watchedFolders: watchedFolders)) {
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

    /// Removes everything stored for a server (called when it's deleted).
    public static func clear(serverID: UUID, defaults: UserDefaults = AppGroup.defaults) {
        for prefix in [statusPrefix, rescanPrefix, credentialPrefix] {
            defaults.removeObject(forKey: prefix + serverID.uuidString)
        }
    }
}
