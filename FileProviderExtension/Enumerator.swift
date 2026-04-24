import FileProvider
import MoorCore

typealias ClientFactory = @Sendable (UUID) async throws -> (any RemoteFileClient, ServerConnection)
typealias ConnectionsLookup = @Sendable () -> [ServerConnection]

/// Enumerates the Moor root (list of servers) or a specific directory on a
/// specific server. Re-lists on every call — change detection is a no-op;
/// Finder polls via `NSFileProviderManager.signalEnumerator`. After each
/// successful remote listing we hand the container to `StalenessScheduler`,
/// which fires a delayed signal so the cached listing expires without anyone
/// having to open the main app.
final class MoorEnumerator: NSObject, NSFileProviderEnumerator {
    private let containerItemIdentifier: NSFileProviderItemIdentifier
    private let container: ItemLocation
    private let connect: ClientFactory
    private let connectionsLookup: ConnectionsLookup
    private let childCountCache: FolderCountCache
    private let errorTracker: EnumerationErrorTracker
    private let staleness: StalenessScheduler
    private let statusRefresher: ServerStatusRefresher

    init(
        containerItemIdentifier: NSFileProviderItemIdentifier,
        container: ItemLocation,
        connect: @escaping ClientFactory,
        connections: @escaping ConnectionsLookup,
        childCountCache: FolderCountCache,
        errorTracker: EnumerationErrorTracker,
        staleness: StalenessScheduler,
        statusRefresher: ServerStatusRefresher
    ) {
        self.containerItemIdentifier = containerItemIdentifier
        self.container = container
        self.connect = connect
        self.connectionsLookup = connections
        self.childCountCache = childCountCache
        self.errorTracker = errorTracker
        self.staleness = staleness
        self.statusRefresher = statusRefresher
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        MoorLog.fileProvider.info("enumerateItems START id=\(self.containerItemIdentifier.rawValue, privacy: .public) location=\(String(describing: self.container), privacy: .public)")

        // Working set: return empty quickly. Used for "recently accessed" UI.
        if containerItemIdentifier == .workingSet {
            observer.didEnumerate([])
            observer.finishEnumerating(upTo: nil)
            errorTracker.clearIfNeeded(for: containerItemIdentifier)
            return
        }

        switch container {
        case .moorRoot:
            // Top-level: list the saved connections as virtual folders. The
            // decoration badge on each folder reflects the last
            // ConnectionStatusStore snapshot; we kick off a background
            // refresh for stale connections so the badge stays fresh while a
            // Moor Finder window is open, even if the main app is closed.
            let servers = connectionsLookup()
            let items = servers.map { MoorFileProviderItem.serverFolder(for: $0) }
            MoorLog.fileProvider.info("enumerateItems: moorRoot returning \(items.count, privacy: .public) server folders")
            observer.didEnumerate(items)
            observer.finishEnumerating(upTo: nil)
            errorTracker.clearIfNeeded(for: containerItemIdentifier)
            Task { [statusRefresher, servers] in
                await statusRefresher.refresh(connections: servers)
            }

        case .serverRoot(let serverID):
            enumerateRemote(serverID: serverID, remotePath: nil, observer: observer)

        case .file(let serverID, let path):
            enumerateRemote(serverID: serverID, remotePath: path, observer: observer)
        }
    }

    private func enumerateRemote(serverID: UUID, remotePath: String?, observer: NSFileProviderEnumerationObserver) {
        let container = self.container
        let parentIdentifier = containerItemIdentifier
        let connect = self.connect
        let cache = self.childCountCache
        let errorTracker = self.errorTracker
        let staleness = self.staleness
        Task {
            do {
                MoorLog.fileProvider.info("enumerateItems: connecting to \(serverID.uuidString, privacy: .public)")
                let (client, connection) = try await connect(serverID)
                let path = remotePath ?? (connection.defaultRemotePath.map(RemotePath.normalize) ?? RemotePath.rootPath)
                MoorLog.fileProvider.info("enumerateItems: listDirectory(\(path, privacy: .public))")
                let entries = try await client.listDirectory(at: path)
                cache.record(serverID: serverID, path: path, count: entries.count)
                let items = entries.map { entry in
                    let cachedCount = entry.isDirectory
                        ? cache.count(serverID: serverID, path: entry.path)
                        : nil
                    return MoorFileProviderItem.forRemote(
                        entry,
                        serverID: serverID,
                        parent: parentIdentifier,
                        childItemCount: cachedCount
                    )
                }
                MoorLog.fileProvider.info("enumerateItems: returning \(items.count, privacy: .public) items")
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
                errorTracker.clearIfNeeded(for: parentIdentifier)
                EnumerationTimestampStore().record(connectionID: serverID)
                staleness.scheduleRefresh(for: parentIdentifier, fingerprint: Self.fingerprint(of: entries))
            } catch {
                let mapped = FileProviderErrorMapper.map(error)
                MoorLog.fileProvider.error("enumerateItems FAILED location=\(String(describing: container), privacy: .public) raw=\(String(reflecting: error), privacy: .public) mapped=\(mapped.domain, privacy: .public)/\(mapped.code, privacy: .public)")
                errorTracker.record(mapped, for: parentIdentifier)
                observer.finishEnumeratingWithError(mapped)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        // We don't track incremental changes — the remote server is the
        // source of truth and we re-list on every enumeration. We also return
        // nil from currentSyncAnchor below, so fileproviderd shouldn't call
        // this path. If it does anyway, say "no changes" rather than throwing
        // syncAnchorExpired — that used to trigger a hot loop with
        // fileproviderd re-enumerating forever.
        observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        // Opt out of incremental change tracking. Returning nil tells
        // fileproviderd not to call enumerateChanges at all — user-initiated
        // refresh still works via NSFileProviderManager.signalEnumerator,
        // which triggers a fresh enumerateItems regardless of anchor state.
        completionHandler(nil)
    }

    /// Order-independent hash of a listing used by `StalenessScheduler` to
    /// decide whether to back off. Two listings hash equal iff every entry
    /// has the same name, size, mtime, and directory bit — the fields Finder
    /// surfaces and that users would consider "unchanged".
    private static func fingerprint(of entries: [RemoteFile]) -> Int {
        var hasher = Hasher()
        let sorted = entries.sorted { $0.name < $1.name }
        for entry in sorted {
            hasher.combine(entry.name)
            hasher.combine(entry.size)
            hasher.combine(entry.modifiedAt)
            hasher.combine(entry.isDirectory)
        }
        return hasher.finalize()
    }
}
