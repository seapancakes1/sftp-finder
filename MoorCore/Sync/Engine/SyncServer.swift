import Foundation

/// What the engine needs to know about one configured server.
public struct SyncServer: Sendable, Hashable {
    public let id: UUID
    /// Shown as the server folder's name in the umbrella domain.
    public var displayName: String
    /// Remote folder that the server folder (or a single domain's root) shows.
    public var rootPath: String
    /// Changes whenever connection settings or credentials change. When it
    /// changes, the engine resets the server's health and probes it
    /// straight away.
    public var settingsFingerprint: String

    public init(id: UUID, displayName: String, rootPath: String, settingsFingerprint: String) {
        self.id = id
        self.displayName = displayName
        self.rootPath = rootPath
        self.settingsFingerprint = settingsFingerprint
    }
}

/// Per-server sync state that the extension publishes for the app.
public struct ServerSyncStatus: Codable, Equatable, Sendable {
    public enum Health: String, Codable, Sendable {
        case unknown
        case connected
        case offline
        case signInProblem
    }

    public var health: Health
    /// Human-readable reason for `offline` / `signInProblem`.
    public var message: String?
    /// Last time any request to the server succeeded.
    public var lastContact: Date?
    /// Last time a scan found a change on the server.
    public var lastChangeSeen: Date?
    /// Number of folders the extension is keeping fresh.
    public var watchedFolders: Int
    public var updatedAt: Date
    /// The `SyncServer.settingsFingerprint` this status was measured with,
    /// so a new extension process restores it only if nothing changed
    /// since. nil from older builds.
    public var settingsFingerprint: String?

    public init(
        health: Health = .unknown,
        message: String? = nil,
        lastContact: Date? = nil,
        lastChangeSeen: Date? = nil,
        watchedFolders: Int = 0,
        updatedAt: Date = Date(),
        settingsFingerprint: String? = nil
    ) {
        self.health = health
        self.message = message
        self.lastContact = lastContact
        self.lastChangeSeen = lastChangeSeen
        self.watchedFolders = watchedFolders
        self.updatedAt = updatedAt
        self.settingsFingerprint = settingsFingerprint
    }
}

/// Things the engine asks of its host (the File Provider extension).
public protocol SyncSignaling: Sendable {
    /// `NSFileProviderManager.signalEnumerator(for: .workingSet)`.
    func signalWorkingSet() async
    /// `signalErrorResolved` for the back-off errors (`serverUnreachable`,
    /// `notAuthenticated`, `cannotSynchronize`), then a working-set signal.
    func signalErrorsResolved() async
}

/// Optional policy callbacks.
/// A local change that could not be applied to the server as-is, for the
/// app's Sync Issues list.
public struct SyncIssue: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case upload, update, rename, delete
        /// The server copy changed while the file was being edited; the
        /// edit was kept as a separate conflict copy.
        case conflict
    }

    public var serverID: UUID
    /// Server path of the item the issue is about.
    public var path: String
    public var kind: Kind
    public var reason: String

    public init(serverID: UUID, path: String, kind: Kind, reason: String) {
        self.serverID = serverID
        self.path = path
        self.kind = kind
        self.reason = reason
    }

    public var filename: String { RemotePath.filename(of: path) }
}

public struct SyncEngineHooks: Sendable {
    /// Returns a user-facing reason if deleting `path` on `serverID` must be
    /// refused (e.g. a Minecraft world folder), or nil to allow it.
    public var protectionReason: @Sendable (_ serverID: UUID, _ path: String) -> String?
    /// Called after a delete was refused for a protection reason, so the
    /// host can offer a guided delete flow in the app.
    public var protectedDeleteAttempted: @Sendable (_ serverID: UUID, _ path: String, _ reason: String) -> Void
    /// Called when a server's published status changes.
    public var statusChanged: @Sendable (_ serverID: UUID, _ status: ServerSyncStatus) -> Void
    /// Called when a local change hit a problem the user should know about.
    public var issue: @Sendable (_ issue: SyncIssue) -> Void
    /// Called when a change to `path` later went through, so earlier issues
    /// about it can be dropped.
    public var issueResolved: @Sendable (_ serverID: UUID, _ path: String) -> Void

    public init(
        protectionReason: @escaping @Sendable (UUID, String) -> String? = { _, _ in nil },
        protectedDeleteAttempted: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        statusChanged: @escaping @Sendable (UUID, ServerSyncStatus) -> Void = { _, _ in },
        issue: @escaping @Sendable (SyncIssue) -> Void = { _ in },
        issueResolved: @escaping @Sendable (UUID, String) -> Void = { _, _ in }
    ) {
        self.protectionReason = protectionReason
        self.protectedDeleteAttempted = protectedDeleteAttempted
        self.statusChanged = statusChanged
        self.issue = issue
        self.issueResolved = issueResolved
    }
}
