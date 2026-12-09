import Foundation

/// The sync engine for one File Provider domain. Every File Provider
/// callback is a thin translation onto one of these methods, so the full
/// sync behaviour can be exercised in unit tests against an in-memory
/// `RemoteFileSystem` without the File Provider framework.
///
/// How a remote change reaches Finder:
/// 1. A scan (scheduled by `ScanScheduler`, or explicit) lists a folder.
/// 2. `MetadataStore.applyListing` diffs it, updates rows and journals one
///    entry per changed row.
/// 3. The engine signals the working set. The system calls
///    `enumerateChanges` on it, and `changes(since:)` replays the journal
///    from the system's anchor.
///
/// How a local change reaches the server: create/modify/delete call the
/// server, and the store is updated with the attributes the server reports
/// afterwards. Item versions derive only from server attributes, so the next
/// scan sees no difference and there is no echo.
public actor SyncEngine {

    // MARK: - Request / result types

    public struct CreateRequest: Sendable {
        public enum Kind: Sendable { case file, directory, symlink, other }
        public var parentID: SyncItemID
        public var filename: String
        public var kind: Kind
        /// Local file with the content; nil for folders (or a dataless reimport).
        public var contents: URL?
        /// `NSFileProviderCreateItemMayAlreadyExist`: a reimport, so adopt
        /// a matching remote item rather than reporting a collision.
        public var mayAlreadyExist: Bool
        /// The local file's modification date, when known. On a reimport it
        /// tells a stale local copy (older than the server's) from local
        /// edits that never reached the server.
        public var contentModificationDate: Date?

        public init(
            parentID: SyncItemID,
            filename: String,
            kind: Kind,
            contents: URL?,
            mayAlreadyExist: Bool,
            contentModificationDate: Date? = nil
        ) {
            self.parentID = parentID
            self.filename = filename
            self.kind = kind
            self.contents = contents
            self.mayAlreadyExist = mayAlreadyExist
            self.contentModificationDate = contentModificationDate
        }
    }

    public struct CreateResult: Sendable {
        public var item: SyncItem
        /// True when a reimported file differed from the server copy that
        /// was adopted: the system should download the server version.
        public var shouldFetchContent: Bool
    }

    public struct ModifyRequest: Sendable {
        public var id: SyncItemID
        /// Content version the local edit was based on.
        public var baseContentVersion: Data?
        /// Set when the item was moved.
        public var newParentID: SyncItemID?
        /// Set when the item was renamed.
        public var newFilename: String?
        /// Set when the file's content changed.
        public var contents: URL?

        public init(id: SyncItemID, baseContentVersion: Data?, newParentID: SyncItemID?, newFilename: String?, contents: URL?) {
            self.id = id
            self.baseContentVersion = baseContentVersion
            self.newParentID = newParentID
            self.newFilename = newFilename
            self.contents = contents
        }
    }

    public struct ModifyResult: Sendable {
        public var item: SyncItem
        /// True when the server had a newer version than the edit was based
        /// on. The edit was saved beside it as a conflict copy, and the
        /// system should download the server version.
        public var shouldFetchContent: Bool
    }

    public struct WorkingSetPage: Sendable {
        public var items: [SyncItem]
        /// Pass back as `after:` for the next page; nil when done.
        public var nextCursor: Int64?
    }

    public struct ChangeSet: Sendable {
        public var updated: [SyncItem]
        public var deleted: [SyncItemID]
        public var anchor: Data
        public var moreComing: Bool
    }

    // MARK: - State

    struct ServerEntry {
        var config: SyncServer
        var fs: any RemoteFileSystem
        var rootRowID: Int64
        var folderName: String
        var status: ServerSyncStatus
        /// When the current offline or sign-in problem began; nil while
        /// there's none.
        var problemSince: Date?
    }

    /// How long a server stays unreachable before its folder is locked
    /// (its downloads evicted, so nothing stale can be opened). Rides out
    /// brief network blips. A sign-in problem locks at once.
    public static let offlineLockDelay: TimeInterval = 60
    /// Upload temporaries untouched this long are leftovers of an upload
    /// that died (the process was killed, or its cleanup never got to
    /// run). Generous, so a server clock that runs behind doesn't make a
    /// live upload look abandoned.
    public static let staleTemporaryAge: TimeInterval = 2 * 3600
    /// Minimum lateness before a folder whose poll didn't produce a listing
    /// counts as overdue (`ScanScheduler.overdueRowIDs`).
    public static let overdueGrace: TimeInterval = 60

    public let domain: SyncDomainKind
    private let store: MetadataStore
    private let signaler: any SyncSignaling
    private let hooks: SyncEngineHooks
    private let clock: @Sendable () -> Date
    /// Lateness before this doesn't count (see `lockTargets`): when this
    /// run of extension processes began, so a folder restored from the
    /// index gets a chance to be polled first.
    private let startedAt: Date
    public var runningSince: Date { startedAt }

    private var servers: [UUID: ServerEntry] = [:]
    /// False until the first `configure`. Until then the engine doesn't
    /// know which servers exist, and an empty answer would tell the system
    /// every server folder was deleted, so calls fail as retryable instead.
    private var isConfigured = false
    private var scheduler: ScanScheduler
    private var materializedKnown = false
    private var busyServers: Set<UUID> = []
    private var inFlight: [UUID: Task<Void, Never>] = [:]
    private var loopTask: Task<Void, Never>?
    private var signalTask: Task<Void, Never>?
    private var lastCompaction: Date?
    private var lastContactPublished: [UUID: Date] = [:]
    /// Folders with a local change (create, upload, move, delete) of a
    /// child in flight, and a counter bumped whenever one starts or ends.
    /// A listing taken while either moved may predate the change, so a scan
    /// drops it instead of undoing the change.
    private var mutationsInFlight: [Int64: Int] = [:]
    private var mutationEpoch: [Int64: UInt64] = [:]
    private var lastKeepAlive: Date?
    /// Stale upload temporaries already asked to be removed by this process.
    private var sweptTemporaries: Set<String> = []
    /// When each folder's activity was last written to the index.
    private var savedActivity: [Int64: Date] = [:]
    private let activitySaveInterval: TimeInterval = 30
    /// The system ends an extension about 5 s after its last request
    /// (measured on macOS 26), and polling only runs while the process
    /// does. While a folder is hot or a scan is running, a working-set
    /// signal this often keeps it alive; otherwise the app's watchdog wakes
    /// it about once a minute.
    private let keepAliveInterval: TimeInterval = 3

    /// A listing younger than this is served from the store when enumerating.
    private let enumerationFreshness: TimeInterval = 2
    /// Journal entries kept when compacting. Anchors older than that expire
    /// and the system re-enumerates the working set.
    private let journalRetention = 50_000
    private let compactionInterval: TimeInterval = 30 * 60
    private let maxScansPerServerPerTick = 4

    public init(
        domain: SyncDomainKind,
        store: MetadataStore,
        signaler: any SyncSignaling,
        hooks: SyncEngineHooks = SyncEngineHooks(),
        policy: ScanScheduler.Policy = ScanScheduler.Policy(),
        clock: @escaping @Sendable () -> Date = { Date() },
        runningSince: Date? = nil
    ) {
        self.domain = domain
        self.store = store
        self.signaler = signaler
        self.hooks = hooks
        self.clock = clock
        self.startedAt = runningSince ?? clock()
        self.scheduler = ScanScheduler(policy: policy)
    }

    // MARK: - Lifecycle

    /// Starts the polling loop. Idempotent.
    public func start(tick: Duration = .seconds(1)) {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: tick)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        signalTask?.cancel()
        signalTask = nil
        for task in inFlight.values { task.cancel() }
    }

    /// One scheduling pass: starts due scans (without waiting for them) and
    /// compacts the journal now and then.
    public func tick() {
        let now = clock()
        let due = scheduler.dueScans(at: now, maxPerServer: maxScansPerServerPerTick, excluding: busyServers)
        for (serverID, rowIDs) in due where servers[serverID] != nil {
            busyServers.insert(serverID)
            inFlight[serverID] = Task { await self.runScans(serverID: serverID, rowIDs: rowIDs) }
        }
        if isConfigured, !busyServers.isEmpty || scheduler.hasHotActivity(at: now),
           lastKeepAlive.map({ now.timeIntervalSince($0) >= keepAliveInterval }) ?? true {
            lastKeepAlive = now
            scheduleSignal()
        }
        if lastCompaction.map({ now.timeIntervalSince($0) > compactionInterval }) ?? true {
            lastCompaction = now
            do {
                try store.compactJournal(keepingLast: journalRetention)
            } catch {
                MoorLog.fileProvider.error("Journal compaction failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Waits for every scan started by `tick()` to finish. For tests and
    /// for "refresh" actions that must report completion.
    public func waitForScans() async {
        while let first = inFlight.first {
            await first.value.value
            if inFlight[first.key] == first.value { inFlight.removeValue(forKey: first.key) }
        }
    }

    private func runScans(serverID: UUID, rowIDs: [Int64]) async {
        defer {
            busyServers.remove(serverID)
            inFlight.removeValue(forKey: serverID)
        }
        for rowID in rowIDs {
            if Task.isCancelled { return }
            do {
                try await scanDirectory(rowID)
            } catch let error as SyncError {
                switch error {
                case .serverUnreachable, .notAuthenticated, .cancelled:
                    return // the rest would fail the same way
                default:
                    continue
                }
            } catch {
                continue
            }
        }
    }

    // MARK: - Configuration

    /// Applies the configured server list. Call at launch and whenever the
    /// app reports a settings change. Servers that belong to this domain
    /// gain a root row; servers that left lose every row, and the journal
    /// turns that into deletions in Finder.
    /// - Parameter restoredStatuses: What an earlier process last published
    ///   per server. A server new to this process starts from it (if its
    ///   settings fingerprint still matches) instead of `.unknown`, so Finder
    ///   keeps showing a known problem until a request says otherwise.
    public func configure(
        servers configs: [SyncServer],
        fileSystems: [UUID: any RemoteFileSystem],
        restoredStatuses: [UUID: ServerSyncStatus] = [:]
    ) throws {
        let wanted = configs.filter { config in
            guard fileSystems[config.id] != nil else { return false }
            switch domain {
            case .umbrella: return true
            case .single(let id): return config.id == id
            }
        }
        let wantedIDs = Set(wanted.map(\.id))
        let names = Self.folderNames(for: wanted)
        var changed = false

        do {
            for storedID in try store.serverIDs() where !wantedIDs.contains(storedID) {
                try store.removeServer(serverID: storedID)
                changed = true
            }
            for id in servers.keys where !wantedIDs.contains(id) {
                servers.removeValue(forKey: id)
                scheduler.untrackServer(id)
                inFlight[id]?.cancel()
            }

            for config in wanted {
                guard let fs = fileSystems[config.id] else { continue }
                let before = try store.serverRoot(serverID: config.id)
                let root = try store.ensureServerRoot(serverID: config.id, path: config.rootPath)
                let rootMoved = before.map { $0.path != root.path } ?? true
                if rootMoved {
                    changed = true
                    scheduler.untrackServer(config.id)
                }
                let folderName = names[config.id] ?? config.displayName
                if var entry = servers[config.id] {
                    let renamed = entry.folderName != folderName
                    let newSettings = entry.config.settingsFingerprint != config.settingsFingerprint
                    entry.config = config
                    entry.fs = fs
                    entry.rootRowID = root.rowID
                    entry.folderName = folderName
                    if newSettings {
                        entry.status = ServerSyncStatus(updatedAt: clock())
                        entry.problemSince = nil
                        scheduler.recordServerOnline(config.id)
                        // New credentials or address: whatever the system is
                        // backing off from may work now. If not, it fails
                        // again and backs off again.
                        let signaler = self.signaler
                        Task { await signaler.signalErrorsResolved() }
                    }
                    servers[config.id] = entry
                    if renamed || newSettings {
                        try store.touch(rowID: root.rowID)
                        changed = true
                    }
                    if newSettings {
                        requestImmediate(rowID: root.rowID, serverID: config.id, at: clock())
                    }
                } else {
                    var status = ServerSyncStatus(updatedAt: clock())
                    var problemSince: Date?
                    if let restored = restoredStatuses[config.id],
                       restored.settingsFingerprint == config.settingsFingerprint {
                        status = restored
                        status.watchedFolders = 0
                        if restored.health == .offline || restored.health == .signInProblem {
                            problemSince = restored.updatedAt
                        }
                    }
                    servers[config.id] = ServerEntry(
                        config: config,
                        fs: fs,
                        rootRowID: root.rowID,
                        folderName: folderName,
                        status: status,
                        problemSince: problemSince
                    )
                    if !rootMoved {
                        // Known from a previous run: the system may still hold
                        // a stale health (badge, menus), so re-report it.
                        try store.touch(rowID: root.rowID)
                        changed = true
                    }
                }
                if !materializedKnown {
                    // Until the system tells us what's materialized, keep
                    // every folder we have a listing of fresh.
                    for dir in try store.listedDirectories(serverID: config.id) {
                        scheduler.track(rowID: dir.rowID, serverID: config.id, scannedAt: dir.listedAt ?? .distantPast)
                        scheduler.setParent(dir.parentRowID, of: dir.rowID)
                    }
                }
            }
        } catch {
            throw SyncError.from(error)
        }
        if !isConfigured {
            isConfigured = true
            // Calls refused while unconfigured put the system into backoff.
            let signaler = self.signaler
            Task { await signaler.signalErrorsResolved() }
            changed = true
        }
        if changed { scheduleSignal() }
    }

    public var hasConfiguration: Bool { isConfigured }

    private func requireConfigured() throws {
        guard isConfigured else {
            throw SyncError.serverUnreachable("Moor hasn't loaded its server list yet. If this Mac is locked, unlock it.")
        }
    }

    /// Unique, Finder-safe folder names for the umbrella domain.
    static func folderNames(for configs: [SyncServer]) -> [UUID: String] {
        var used = Set<String>()
        var result: [UUID: String] = [:]
        let ordered = configs.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        for config in ordered {
            var base = config.displayName
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasPrefix(".") { base.removeFirst() }
            if base.isEmpty { base = "Server" }
            var candidate = base
            var n = 2
            while used.contains(candidate.lowercased()) {
                candidate = "\(base) (\(n))"
                n += 1
            }
            used.insert(candidate.lowercased())
            result[config.id] = candidate
        }
        return result
    }

    // MARK: - Status

    /// Folders being polled, across all servers.
    public var watchedFolderCount: Int { scheduler.trackedRowIDs.count }

    public func status(of serverID: UUID) -> ServerSyncStatus? {
        servers[serverID].map { status(for: $0) }
    }

    private func status(for entry: ServerEntry) -> ServerSyncStatus {
        var status = entry.status
        status.watchedFolders = scheduler.trackedCount(for: entry.config.id)
        status.settingsFingerprint = entry.config.settingsFingerprint
        return status
    }

    private func recordSuccess(_ serverID: UUID) {
        guard var entry = servers[serverID] else { return }
        let now = clock()
        let previous = entry.status.health
        entry.status.lastContact = now
        entry.status.message = nil
        entry.problemSince = nil
        if previous != .connected {
            entry.status.health = .connected
            entry.status.updatedAt = now
            servers[serverID] = entry
            scheduler.recordServerOnline(serverID)
            touchServerRoot(entry)
            publish(entry)
            if previous == .offline || previous == .signInProblem {
                Task { await signaler.signalErrorsResolved() }
            }
        } else {
            servers[serverID] = entry
            // Refresh "last contact" for the app at most every 15 s.
            if lastContactPublished[serverID].map({ now.timeIntervalSince($0) > 15 }) ?? true {
                publish(entry)
            }
        }
    }

    private func recordFailure(_ serverID: UUID, _ error: RemoteError) {
        let health: ServerSyncStatus.Health
        switch error {
        case .unreachable, .connectionLost, .timedOut:
            health = .offline
        case .authenticationFailed, .hostKeyMismatch:
            health = .signInProblem
        case .cancelled:
            return
        default:
            // The server answered, it just said no.
            recordSuccess(serverID)
            return
        }
        guard var entry = servers[serverID] else { return }
        let now = clock()
        scheduler.recordServerOffline(serverID, at: now)
        let changedHealth = entry.status.health != health
        if entry.problemSince == nil { entry.problemSince = now }
        entry.status.health = health
        entry.status.message = error.description
        entry.status.updatedAt = now
        servers[serverID] = entry
        if changedHealth {
            touchServerRoot(entry)
            publish(entry)
        }
    }

    private func publish(_ entry: ServerEntry) {
        lastContactPublished[entry.config.id] = clock()
        hooks.statusChanged(entry.config.id, status(for: entry))
    }

    /// Re-reports the server folder so its badge and the health its
    /// contents inherit update.
    private func touchServerRoot(_ entry: ServerEntry) {
        guard case .umbrella = domain else { return }
        do {
            try store.touch(rowID: entry.rootRowID)
            scheduleSignal()
        } catch {
            MoorLog.fileProvider.error("touch(server root) failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Runs a remote call and feeds the outcome into the server's health.
    private func remote<T>(_ entry: ServerEntry, _ body: (any RemoteFileSystem) async throws -> T) async throws -> T {
        do {
            let value = try await body(entry.fs)
            recordSuccess(entry.config.id)
            return value
        } catch let error as RemoteError {
            recordFailure(entry.config.id, error)
            throw error
        } catch is CancellationError {
            throw RemoteError.cancelled
        }
    }

    // MARK: - Signalling

    /// Coalesces working-set signals: many changes in quick succession
    /// produce one `enumerateChanges` pass.
    private func scheduleSignal() {
        guard signalTask == nil else { return }
        signalTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            self.signalFired()
            MoorLog.sync.debug("signal working set")
            await signaler.signalWorkingSet()
        }
    }

    private func signalFired() {
        signalTask = nil
    }

    // MARK: - Items

    private func requireRow(_ rowID: Int64) throws -> StoredItem {
        guard let row = try store.item(rowID: rowID) else { throw SyncError.noSuchItem }
        return row
    }

    private func requireEntry(_ serverID: UUID) throws -> ServerEntry {
        guard let entry = servers[serverID] else { throw SyncError.noSuchItem }
        return entry
    }

    /// The container identifier Finder uses for a server's root folder.
    private func rootContainerID(for entry: ServerEntry) -> SyncItemID {
        switch domain {
        case .umbrella: return .server(entry.config.id)
        case .single: return .root
        }
    }

    private func umbrellaRootItem() -> SyncItem {
        let kind = SyncItem.Kind.root
        return SyncItem(
            id: .root, parentID: .root, filename: "Moor", kind: kind,
            size: nil, modifiedAt: nil, permissions: nil,
            capabilities: [.read, .enumerate],
            serverHealth: nil,
            contentVersion: SyncItem.contentVersion(kind: kind, size: nil, modifiedAt: nil),
            metadataVersion: SyncItem.metadataVersion(filename: "Moor", parentID: .root, kind: kind, permissions: nil, serverHealth: nil)
        )
    }

    private func serverRootItem(_ entry: ServerEntry) -> SyncItem {
        switch domain {
        case .umbrella:
            let kind = SyncItem.Kind.serverFolder
            let health = entry.status.health
            return SyncItem(
                id: .server(entry.config.id), parentID: .root, filename: entry.folderName, kind: kind,
                size: nil, modifiedAt: nil, permissions: nil,
                capabilities: [.read, .enumerate, .addSubItems],
                serverHealth: health,
                contentVersion: SyncItem.contentVersion(kind: kind, size: nil, modifiedAt: nil),
                metadataVersion: SyncItem.metadataVersion(filename: entry.folderName, parentID: .root, kind: kind,
                                                          permissions: nil, serverHealth: health)
            )
        case .single:
            let kind = SyncItem.Kind.root
            return SyncItem(
                id: .root, parentID: .root, filename: entry.folderName, kind: kind,
                size: nil, modifiedAt: nil, permissions: nil,
                capabilities: [.read, .enumerate, .addSubItems],
                // TODO: the root container isn't re-reported when health
                // changes, so a `single` domain's actions see a stale value.
                serverHealth: entry.status.health,
                contentVersion: SyncItem.contentVersion(kind: kind, size: nil, modifiedAt: nil),
                metadataVersion: SyncItem.metadataVersion(filename: entry.folderName, parentID: .root, kind: kind,
                                                          permissions: nil, serverHealth: entry.status.health)
            )
        }
    }

    private func makeItem(_ row: StoredItem, _ entry: ServerEntry) -> SyncItem {
        guard let parentRowID = row.parentRowID else { return serverRootItem(entry) }
        let parentID: SyncItemID = parentRowID == entry.rootRowID ? rootContainerID(for: entry) : .row(parentRowID)
        let kind: SyncItem.Kind
        let capabilities: SyncItem.Capabilities
        switch row.kind {
        case .directory:
            kind = .directory
            capabilities = [.read, .enumerate, .addSubItems, .rename, .reparent, .delete]
        case .file:
            kind = .file
            capabilities = [.read, .write, .rename, .reparent, .delete, .evict]
        case .symlink, .other:
            kind = .brokenLink
            capabilities = [.read, .rename, .reparent, .delete]
        }
        let size: Int64? = kind == .directory ? nil : row.size
        return SyncItem(
            id: .row(row.rowID), parentID: parentID, filename: row.name, kind: kind,
            size: size, modifiedAt: row.modifiedAt, permissions: row.permissions,
            capabilities: capabilities, serverHealth: nil,
            contentVersion: SyncItem.contentVersion(kind: kind, size: size, modifiedAt: row.modifiedAt),
            metadataVersion: SyncItem.metadataVersion(filename: row.name, parentID: parentID, kind: kind,
                                                      permissions: row.permissions, serverHealth: nil)
        )
    }

    /// The folder an identifier names, as a store row.
    private func resolveDirectory(_ id: SyncItemID) throws -> (ServerEntry, StoredItem) {
        switch (id, domain) {
        case (.root, .single(let serverID)), (.server(let serverID), .umbrella):
            let entry = try requireEntry(serverID)
            return (entry, try requireRow(entry.rootRowID))
        case (.row(let rowID), _):
            let row = try requireRow(rowID)
            guard row.kind == .directory else { throw SyncError.noSuchItem }
            return (try requireEntry(row.serverID), row)
        default:
            throw SyncError.noSuchItem
        }
    }

    public func item(for id: SyncItemID) throws -> SyncItem {
        try requireConfigured()
        do {
            switch (id, domain) {
            case (.root, .umbrella):
                return umbrellaRootItem()
            case (.root, .single(let serverID)), (.server(let serverID), .umbrella):
                return serverRootItem(try requireEntry(serverID))
            case (.row(let rowID), _):
                let row = try requireRow(rowID)
                return makeItem(row, try requireEntry(row.serverID))
            default:
                throw SyncError.noSuchItem
            }
        } catch {
            throw SyncError.from(error)
        }
    }

    /// The server an item belongs to, if any.
    public func serverID(for id: SyncItemID) -> UUID? {
        switch (id, domain) {
        case (.server(let serverID), .umbrella), (.root, .single(let serverID)):
            return serverID
        case (.row(let rowID), _):
            return (try? store.item(rowID: rowID))?.serverID
        default:
            return nil
        }
    }

    // MARK: - Enumeration

    /// Children of a folder. Re-lists it unless a listing is only seconds
    /// old. If the server is unreachable, serves the last listing, or throws
    /// when there is none.
    public func enumerateContainer(_ id: SyncItemID) async throws -> [SyncItem] {
        try requireConfigured()
        do {
            if case (.root, .umbrella) = (id, domain) {
                return servers.values
                    .sorted { $0.folderName.localizedStandardCompare($1.folderName) == .orderedAscending }
                    .map { serverRootItem($0) }
            }
            let (entry, dir) = try resolveDirectory(id)
            let now = clock()
            noteActivity(rowID: dir.rowID, serverID: entry.config.id, at: now)
            let fresh = dir.isListed && (dir.listedAt.map { now.timeIntervalSince($0) < enumerationFreshness } ?? false)
            if !fresh {
                do {
                    try await scanDirectory(dir.rowID)
                } catch let error as SyncError {
                    // Never show an old listing as if it were current: the
                    // folder stays closed, with why, until the server
                    // answers.
                    let shown = dir.rowID == entry.rootRowID ? entry.folderName : dir.name
                    switch error {
                    case .serverUnreachable:
                        throw SyncError.serverUnreachable(
                            "\(entry.folderName) can't be reached right now, so Moor can't show what's in “\(shown)”. "
                                + "Control-click the server's folder and choose Try Connecting Now, or wait: Moor keeps trying.")
                    case .notAuthenticated:
                        throw SyncError.notAuthenticated(
                            "Moor can't sign in to \(entry.folderName). Control-click the server's folder and choose Sign In.")
                    default:
                        throw error
                    }
                }
            }
            guard let current = try store.item(rowID: dir.rowID) else { throw SyncError.noSuchItem }
            let entryNow = try requireEntry(current.serverID)
            return try store.children(of: current.rowID)
                .filter { $0.kind != .other }
                .map { makeItem($0, entryNow) }
        } catch {
            throw SyncError.from(error)
        }
    }

    /// Re-lists one folder and journals the differences. Returns whether
    /// anything changed.
    @discardableResult
    public func scanDirectory(_ rowID: Int64) async throws -> Bool {
        guard let dir = try store.item(rowID: rowID), dir.kind == .directory,
              let entry = servers[dir.serverID] else {
            scheduler.untrack(rowID: rowID)
            return false
        }
        let epochBefore = mutationEpoch[rowID, default: 0]
        let entries: [RemoteItem]
        do {
            entries = try await remote(entry) { try await $0.list(dir.path) }
        } catch let error as RemoteError {
            scheduler.recordFailedScan(rowID: rowID, at: clock())
            switch error {
            case .notFound, .wrongKind:
                return try await handleVanishedDirectory(dir, entry: entry, epochBefore: epochBefore)
            default:
                throw SyncError(error)
            }
        }
        // Awaiting let other calls run on the actor: re-check that the row
        // still names the folder that was listed, and that no local change
        // in it started or finished meanwhile, before writing anything.
        guard let current = try store.item(rowID: rowID), current.path == dir.path, current.kind == .directory else {
            return false
        }
        guard !listingMayBeStale(rowID, epochBefore: epochBefore) else {
            MoorLog.sync.debug("scan \(rowID, privacy: .public): dropped, a local change overlapped")
            scheduler.recordFailedScan(rowID: rowID, at: clock())
            return false
        }
        let visible = entries.filter { $0.kind != .other }
        let changes: ListingChanges
        do {
            changes = try store.applyListing(parentRowID: rowID, entries: visible, markListed: true, at: clock())
        } catch {
            throw SyncError.from(error)
        }
        let now = clock()
        MoorLog.sync.debug("scan \(rowID, privacy: .public): \(visible.count, privacy: .public) entries, \(changes.isEmpty ? "unchanged" : "changed", privacy: .public)")
        scheduler.track(rowID: rowID, serverID: entry.config.id)
        scheduler.setParent(current.parentRowID, of: rowID)
        scheduler.recordScan(rowID: rowID, at: now, changed: !changes.isEmpty)
        sweepStaleTemporaries(in: entries, folderRowID: rowID, entry: entry, at: now)
        if !changes.isEmpty {
            if var updated = servers[entry.config.id] {
                updated.status.lastChangeSeen = now
                servers[entry.config.id] = updated
            }
            scheduleSignal()
        }
        return !changes.isEmpty
    }

    /// The folder couldn't be listed (gone, or now a file). One failed
    /// listing isn't proof: the folder may have been renamed by a local
    /// move still finishing. So re-list the parent, which removes the row
    /// through the normal diff (and its guards) if it's really gone.
    private func handleVanishedDirectory(_ dir: StoredItem, entry: ServerEntry, epochBefore: UInt64) async throws -> Bool {
        guard let current = try store.item(rowID: dir.rowID), current.path == dir.path,
              !listingMayBeStale(dir.rowID, epochBefore: epochBefore) else {
            return false
        }
        if dir.isServerRoot {
            // The configured root is gone. Keep the server folder; surface it.
            guard var updated = servers[entry.config.id] else { return false }
            updated.status.message = "The folder \(dir.path) doesn't exist on the server."
            updated.status.updatedAt = clock()
            servers[entry.config.id] = updated
            publish(updated)
            return false
        }
        guard let parent = dir.parentRowID else { return false }
        noteActivity(rowID: parent, serverID: entry.config.id, at: clock())
        let changed = try await scanDirectory(parent)
        if try store.item(rowID: dir.rowID) == nil {
            scheduler.untrack(rowID: dir.rowID)
        }
        return changed
    }

    // MARK: - Local changes in flight

    private func beginMutation(_ folders: [Int64]) {
        for folder in folders {
            mutationsInFlight[folder, default: 0] += 1
            mutationEpoch[folder, default: 0] &+= 1
        }
    }

    private func endMutation(_ folders: [Int64]) {
        for folder in folders {
            let remaining = mutationsInFlight[folder, default: 1] - 1
            mutationsInFlight[folder] = remaining > 0 ? remaining : nil
            mutationEpoch[folder, default: 0] &+= 1
        }
    }

    private func listingMayBeStale(_ rowID: Int64, epochBefore: UInt64) -> Bool {
        mutationsInFlight[rowID, default: 0] > 0 || mutationEpoch[rowID, default: 0] != epochBefore
    }

    // MARK: - Working set

    public func currentAnchor() throws -> Data {
        do {
            return try store.currentAnchor().encoded
        } catch {
            throw SyncError.from(error)
        }
    }

    /// Full enumeration of everything known, for a fresh working-set
    /// enumeration (first launch, or after an anchor expired).
    public func workingSetPage(after cursor: Int64?, limit: Int) throws -> WorkingSetPage {
        try requireConfigured()
        do {
            var items: [SyncItem] = []
            if cursor == nil, case .umbrella = domain {
                items += servers.values.map { serverRootItem($0) }
            }
            let pageSize = max(1, limit)
            let rows = try store.allItems(afterRowID: cursor, limit: pageSize)
            for row in rows where !row.isServerRoot && row.kind != .other {
                guard let entry = servers[row.serverID] else { continue }
                items.append(makeItem(row, entry))
            }
            let next = rows.count == pageSize ? rows.last?.rowID : nil
            return WorkingSetPage(items: items, nextCursor: next)
        } catch {
            throw SyncError.from(error)
        }
    }

    /// Changes since `anchor`. Throws `.syncAnchorExpired` when the anchor
    /// is from another store or was compacted away; the system then
    /// re-enumerates the working set from scratch.
    public func changes(since anchorData: Data, limit: Int) throws -> ChangeSet {
        try requireConfigured()
        do {
            let anchor: SyncAnchor
            do {
                anchor = try SyncAnchor(decoding: anchorData)
            } catch {
                throw SyncError.syncAnchorExpired
            }
            guard anchor.epoch == store.epoch else { throw SyncError.syncAnchorExpired }
            let batch = try store.changes(since: anchor, limit: max(1, limit))

            var updated: [SyncItem] = []
            var updatedIDs = Set<SyncItemID>()
            for row in batch.upserted where row.kind != .other {
                guard let entry = servers[row.serverID] else { continue }
                if row.isServerRoot, case .single = domain { continue }
                let item = makeItem(row, entry)
                updated.append(item)
                updatedIDs.insert(item.id)
            }
            var deleted: [SyncItemID] = []
            for ref in batch.deleted {
                let id: SyncItemID
                if ref.isServerRoot {
                    guard case .umbrella = domain else { continue }
                    id = .server(ref.serverID)
                } else {
                    id = .row(ref.rowID)
                }
                // A server removed and re-added within one batch: its folder
                // exists, so don't also report it deleted.
                if updatedIDs.contains(id) || (ref.isServerRoot && servers[ref.serverID] != nil) { continue }
                deleted.append(id)
            }
            return ChangeSet(updated: updated, deleted: deleted, anchor: batch.nextAnchor.encoded, moreComing: batch.moreComing)
        } catch {
            throw SyncError.from(error)
        }
    }

    // MARK: - Materialized set and refresh

    /// The folders the system has materialized on disk. They are the ones
    /// whose remote changes must be pushed (see
    /// `materializedItemsDidChange` in NSFileProviderReplicatedExtension.h).
    public func setMaterializedContainers(_ ids: Set<SyncItemID>) {
        var rows: [Int64: UUID] = [:]
        for id in ids {
            switch (id, domain) {
            case (.root, .single(let serverID)), (.server(let serverID), .umbrella):
                if let entry = servers[serverID] { rows[entry.rootRowID] = serverID }
            case (.row(let rowID), _):
                if let row = try? store.item(rowID: rowID), row.kind == .directory {
                    rows[rowID] = row.serverID
                }
            default:
                break
            }
        }
        materializedKnown = true
        let now = clock()
        scheduler.retain(Set(rows.keys), at: now)
        for (rowID, serverID) in rows {
            let row = try? store.item(rowID: rowID)
            let activeAt = (try? store.activity(rowID: rowID)) ?? nil
            scheduler.track(rowID: rowID, serverID: serverID, scannedAt: row?.listedAt, activeAt: activeAt)
            scheduler.setParent(row?.parentRowID, of: rowID)
        }
    }

    /// When the next poll is due, for the app's watchdog: the system ends an
    /// idle extension within seconds, so between polls it usually isn't
    /// running.
    public var nextScanDate: Date? { scheduler.nextScanDate(at: clock()) }

    /// Removes upload temporaries an upload that died left in this folder:
    /// files only, untouched for `staleTemporaryAge`, and only while the
    /// file they were for is there too. A temporary whose file is missing
    /// may be the only copy (a replace or case-only rename cut short), so
    /// it stays. Skipped while a local change in the folder is in flight.
    private func sweepStaleTemporaries(in entries: [RemoteItem], folderRowID: Int64, entry: ServerEntry, at now: Date) {
        guard mutationsInFlight[folderRowID, default: 0] == 0 else { return }
        let present = Set(entries.filter { $0.kind != .directory && !RemoteTempNaming.isTemporary($0.name) }.map(\.name))
        let stale = entries.filter { item in
            guard item.kind == .file, !sweptTemporaries.contains(item.path),
                  let target = RemoteTempNaming.targetName(of: item.name), present.contains(target),
                  let modified = item.modifiedAt else { return false }
            return now.timeIntervalSince(modified) > Self.staleTemporaryAge
        }
        for item in stale {
            sweptTemporaries.insert(item.path)
            MoorLog.sync.notice("Removing a leftover upload temporary: \(item.path, privacy: .private)")
            Task { _ = try? await self.remote(entry) { try await $0.removeFile(item.path) } }
        }
    }

    /// Items whose downloaded contents Moor can't vouch for, so the app
    /// evicts them (anything evicted is listed or downloaded live when next
    /// opened, which fails with an explanation while the server can't be
    /// reached):
    /// - a server's folder, while it needs a sign-in, or once it has been
    ///   unreachable for `offlineLockDelay`;
    /// - otherwise each folder whose poll is overdue
    ///   (`ScanScheduler.overdueRowIDs`).
    public func lockTargets() -> [SyncItemID] {
        let now = clock()
        // Servers whose folders the overdue rule leaves alone: locked whole,
        // or offline and still within `offlineLockDelay` (their polls fail
        // too, and a blip shouldn't lock anything).
        var lockedServers = Set<UUID>()
        var targets: [SyncItemID] = []
        for entry in servers.values.sorted(by: { $0.config.id.uuidString < $1.config.id.uuidString }) {
            if entry.status.health == .offline { lockedServers.insert(entry.config.id) }
            let locked: Bool
            switch entry.status.health {
            case .signInProblem:
                locked = true
            case .offline:
                locked = entry.problemSince.map { now.timeIntervalSince($0) >= Self.offlineLockDelay } ?? false
            case .connected, .unknown:
                locked = false
            }
            guard locked else { continue }
            lockedServers.insert(entry.config.id)
            switch domain {
            case .umbrella: targets.append(.server(entry.config.id))
            case .single: targets.append(.root)
            }
        }
        let rootRows = Set(servers.values.map(\.rootRowID))
        for rowID in scheduler.overdueRowIDs(at: now, notBefore: startedAt, grace: Self.overdueGrace) {
            guard let serverID = scheduler.serverID(of: rowID), !lockedServers.contains(serverID) else { continue }
            if rootRows.contains(rowID) {
                switch domain {
                case .umbrella: targets.append(.server(serverID))
                case .single: targets.append(.root)
                }
            } else {
                targets.append(.row(rowID))
            }
        }
        return targets
    }

    /// A folder's activity sets how often it's polled. It's also saved in
    /// the index, because the system ends idle extensions within seconds
    /// and a fresh process would otherwise treat every folder as cold.
    private func noteActivity(rowID: Int64, serverID: UUID, at now: Date) {
        scheduler.noteActivity(rowID: rowID, serverID: serverID, at: now)
        saveActivity(rowID, at: now)
    }

    private func requestImmediate(rowID: Int64, serverID: UUID, at now: Date) {
        scheduler.requestImmediate(rowID: rowID, serverID: serverID, at: now)
        saveActivity(rowID, at: now)
    }

    private func saveActivity(_ rowID: Int64, at now: Date) {
        if let saved = savedActivity[rowID], now.timeIntervalSince(saved) < activitySaveInterval { return }
        do {
            try store.setActivity(rowID: rowID, at: now)
            savedActivity[rowID] = now
        } catch {
            MoorLog.fileProvider.error("Couldn't save folder activity: \(String(describing: error), privacy: .public)")
        }
    }

    /// Explicit refresh (Finder action or the app's Refresh button). Lists
    /// the given folders, or the parents of given files, right away and
    /// waits for the results.
    public func refresh(_ ids: [SyncItemID]) async throws {
        try requireConfigured()
        var targets: [Int64] = []
        for id in ids {
            switch (id, domain) {
            case (.root, .umbrella):
                targets += servers.values.map(\.rootRowID)
            case (.root, .single), (.server, .umbrella):
                if let resolved = try? resolveDirectory(id) { targets.append(resolved.1.rowID) }
            case (.row(let rowID), _):
                guard let row = try? store.item(rowID: rowID) else { continue }
                if row.kind == .directory {
                    targets.append(rowID)
                } else if let parent = row.parentRowID {
                    targets.append(parent)
                }
            default:
                continue
            }
        }
        var firstError: SyncError?
        for rowID in targets {
            guard let row = try? store.item(rowID: rowID) else { continue }
            noteActivity(rowID: rowID, serverID: row.serverID, at: clock())
            do {
                try await scanDirectory(rowID)
            } catch {
                firstError = firstError ?? SyncError.from(error)
            }
        }
        if let firstError { throw firstError }
    }

    /// The app asked for a rescan of a server (path nil: every watched
    /// folder) or one remote folder. Scans run on the next tick.
    public func requestRescan(serverID: UUID, path: String?) {
        guard let entry = servers[serverID] else { return }
        let now = clock()
        if let path, let row = try? store.item(serverID: serverID, path: RemotePath.normalize(path)), row.kind == .directory {
            requestImmediate(rowID: row.rowID, serverID: serverID, at: now)
            return
        }
        var rows = scheduler.trackedRowIDs.filter { rowID in
            (try? store.item(rowID: rowID))?.serverID == serverID
        }
        rows.insert(entry.rootRowID)
        for rowID in rows {
            requestImmediate(rowID: rowID, serverID: serverID, at: now)
        }
    }

    // MARK: - Contents

    /// Downloads a file into `directory` (the domain's temporary directory)
    /// and returns the file plus the item describing exactly what was
    /// downloaded.
    public func fetchContents(_ id: SyncItemID, into directory: URL, progress: TransferProgress?) async throws -> (URL, SyncItem) {
        try requireConfigured()
        let destination = directory.appendingPathComponent("fetch-\(UUID().uuidString)")
        do {
            guard case .row(let rowID) = id else { throw SyncError.noSuchItem }
            let row = try requireRow(rowID)
            let entry = try requireEntry(row.serverID)
            if let parent = row.parentRowID {
                noteActivity(rowID: parent, serverID: entry.config.id, at: clock())
            }
            switch row.kind {
            case .directory:
                throw SyncError.noSuchItem
            case .symlink, .other:
                // Dangling link: present it as an empty file.
                guard FileManager.default.createFile(atPath: destination.path, contents: Data()) else {
                    throw SyncError.other("Couldn't create a temporary file.")
                }
                return (destination, makeItem(row, entry))
            case .file:
                break
            }
            let downloaded: RemoteItem
            do {
                downloaded = try await remote(entry) { try await $0.download(row.path, to: destination, progress: progress) }
            } catch RemoteError.notFound {
                try? store.delete(rowID: row.rowID)
                scheduleSignal()
                throw SyncError.noSuchItem
            } catch let error as RemoteError where error.isTransient {
                // Finder shows this when opening the file fails.
                throw SyncError.serverUnreachable(
                    "“\(row.name)” isn't on this Mac yet, and \(entry.folderName) can't be reached right now. "
                        + "Files you've opened before still open while it's offline.")
            } catch RemoteError.authenticationFailed, RemoteError.hostKeyMismatch {
                throw SyncError.notAuthenticated(
                    "Moor can't sign in to \(entry.folderName), so “\(row.name)” can't be downloaded. "
                        + "Control-click the server's folder and choose Sign In.")
            }
            // Record what was downloaded, if the row still names that path.
            var result = row
            if let current = try store.item(rowID: rowID), current.path == row.path, let parent = current.parentRowID,
               downloaded.kind == .file {
                result = try store.upsert(parentRowID: parent, item: downloaded)
            }
            return (destination, makeItem(result, try requireEntry(result.serverID)))
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw SyncError.from(error)
        }
    }

    // MARK: - Create

    /// Finder-generated files that should never reach a server.
    static func isExcludedName(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == "Icon\r" || name == ".localized"
            || RemoteTempNaming.isTemporary(name)
    }

    public func createItem(_ request: CreateRequest, progress: TransferProgress?) async throws -> CreateResult {
        try requireConfigured()
        var target: IssueTarget?
        do {
            if Self.isExcludedName(request.filename) { throw SyncError.excludedFromSync }
            if case (.root, .umbrella) = (request.parentID, domain) {
                // The umbrella root only holds server folders.
                throw SyncError.excludedFromSync
            }
            switch request.kind {
            case .file, .directory: break
            case .symlink, .other: throw SyncError.excludedFromSync
            }
            let (entry, parent) = try resolveDirectory(request.parentID)
            noteActivity(rowID: parent.rowID, serverID: entry.config.id, at: clock())
            let path = RemotePath.appending(request.filename, to: parent.path)
            target = IssueTarget(serverID: entry.config.id, path: path)
            beginMutation([parent.rowID])
            defer { endMutation([parent.rowID]) }

            let created: RemoteItem
            var shouldFetch = false
            if request.kind == .directory {
                do {
                    created = try await remote(entry) { try await $0.createDirectory(path) }
                } catch RemoteError.alreadyExists {
                    // Adopt an existing folder: the contents merge, nothing is lost.
                    let existing = try await remote(entry) { try await $0.stat(path) }
                    guard existing.isDirectory else { throw SyncError.filenameCollision }
                    created = existing
                }
            } else {
                if let existing = try await statIfExists(entry, path) {
                    guard request.mayAlreadyExist, existing.kind == .file else { throw SyncError.filenameCollision }
                    created = existing
                    if let local = request.contents {
                        shouldFetch = try await reconcileReimport(local, request: request, with: existing,
                                                                  parent: parent, entry: entry, progress: progress)
                    }
                } else {
                    let source = try request.contents ?? emptyFile()
                    created = try await remote(entry) { try await $0.upload(from: source, to: path, progress: progress) }
                }
            }

            guard let parentNow = try store.item(rowID: parent.rowID), parentNow.path == parent.path else {
                throw SyncError.noSuchItem
            }
            let row = try store.upsert(parentRowID: parentNow.rowID, item: created)
            if !shouldFetch { reportResolved(target) }
            return CreateResult(item: makeItem(row, try requireEntry(row.serverID)), shouldFetchContent: shouldFetch)
        } catch {
            throw reportFailure(error, kind: .upload, target: target)
        }
    }

    /// Files up to this size are compared byte for byte on a reimport when
    /// sizes match but dates don't; larger ones are trusted by size.
    private let reimportCompareLimit: Int64 = 8 << 20

    /// A reimported file whose server copy exists. Returns whether the
    /// system should download the server version. Never loses either copy:
    /// a local file newer than the server's may hold edits that never
    /// reached it, so it goes up as a conflict copy first.
    private func reconcileReimport(
        _ local: URL,
        request: CreateRequest,
        with existing: RemoteItem,
        parent: StoredItem,
        entry: ServerEntry,
        progress: TransferProgress?
    ) async throws -> Bool {
        let localSize = (try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
        let localDate = request.contentModificationDate
        var sameDate = false
        if let localDate, let serverDate = existing.modifiedAt {
            sameDate = abs(localDate.timeIntervalSince(serverDate)) < 1
        }
        if localSize == existing.size {
            if sameDate { return false }
            if existing.size > reimportCompareLimit { return false }
            if try await serverCopy(of: existing, in: entry, equals: local) { return false }
        }
        if let localDate, let serverDate = existing.modifiedAt, localDate <= serverDate {
            // An older copy of what the server has now: just refresh it.
            return true
        }
        let conflictName = try await saveConflictCopy(local, of: request.filename, in: parent, entry: entry, progress: progress)
        hooks.issue(SyncIssue(
            serverID: entry.config.id,
            path: existing.path,
            kind: .conflict,
            reason: "This Mac had a different version. It was saved as “\(conflictName)”."
        ))
        return true
    }

    private func serverCopy(of item: RemoteItem, in entry: ServerEntry, equals local: URL) async throws -> Bool {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("moor-compare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await remote(entry) { try await $0.download(item.path, to: temporary, progress: nil) }
        return FileManager.default.contentsEqual(atPath: temporary.path, andPath: local.path)
    }

    /// Uploads `contents` beside `name` under a conflict name and records
    /// it. Returns the name used.
    private func saveConflictCopy(
        _ contents: URL,
        of name: String,
        in parent: StoredItem,
        entry: ServerEntry,
        progress: TransferProgress?
    ) async throws -> String {
        let conflictName = Self.conflictName(for: name, at: clock())
        let conflictPath = RemotePath.appending(conflictName, to: parent.path)
        let uploaded = try await remote(entry) { try await $0.upload(from: contents, to: conflictPath, progress: progress) }
        if let parentNow = try store.item(rowID: parent.rowID), parentNow.path == parent.path {
            _ = try store.upsert(parentRowID: parent.rowID, item: uploaded)
            scheduleSignal()
        }
        return conflictName
    }

    // MARK: - Sync issues

    private struct IssueTarget {
        var serverID: UUID
        var path: String
    }

    /// Normalizes `error` and tells the host about it if the user should
    /// see it in Sync Issues.
    private func reportFailure(_ error: Error, kind: SyncIssue.Kind, target: IssueTarget?) -> SyncError {
        let sync = SyncError.from(error)
        if sync.isUserVisibleIssue, let target {
            hooks.issue(SyncIssue(serverID: target.serverID, path: target.path, kind: kind, reason: sync.description))
        }
        return sync
    }

    private func reportResolved(_ target: IssueTarget?) {
        guard let target else { return }
        hooks.issueResolved(target.serverID, target.path)
    }

    private func statIfExists(_ entry: ServerEntry, _ path: String) async throws -> RemoteItem? {
        do {
            return try await remote(entry) { try await $0.stat(path) }
        } catch RemoteError.notFound {
            return nil
        }
    }

    private func emptyFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-empty-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: Data()) else {
            throw SyncError.other("Couldn't create a temporary file.")
        }
        return url
    }

    // MARK: - Modify

    public func modifyItem(_ request: ModifyRequest, progress: TransferProgress?) async throws -> ModifyResult {
        try requireConfigured()
        var target: IssueTarget?
        var issueKind = SyncIssue.Kind.update
        do {
            guard case .row(let rowID) = request.id else {
                // Roots and server folders can't be renamed or moved.
                // Returning them unchanged makes the system undo the edit.
                return ModifyResult(item: try item(for: request.id), shouldFetchContent: false)
            }
            var row = try requireRow(rowID)
            let entry = try requireEntry(row.serverID)
            guard let parentRowID = row.parentRowID else {
                return ModifyResult(item: makeItem(row, entry), shouldFetchContent: false)
            }
            noteActivity(rowID: parentRowID, serverID: entry.config.id, at: clock())
            target = IssueTarget(serverID: entry.config.id, path: row.path)

            // 1. Rename / move.
            var keepIssue = false
            if request.newParentID != nil || request.newFilename != nil {
                issueKind = .rename
                let moved = try await move(row, entry: entry, to: request.newParentID, name: request.newFilename)
                row = moved.row
                if moved.refused {
                    keepIssue = true
                } else {
                    reportResolved(target)
                    target = IssueTarget(serverID: entry.config.id, path: row.path)
                }
            }

            // 2. Content.
            var shouldFetch = false
            if let contents = request.contents, row.kind == .file {
                issueKind = .update
                (row, shouldFetch) = try await upload(contents, over: row, entry: entry,
                                                      baseContentVersion: request.baseContentVersion,
                                                      progress: progress)
            }
            // A conflict (shouldFetch) or a refused move left an issue about
            // this path; keep it.
            if !shouldFetch && !keepIssue { reportResolved(target) }
            return ModifyResult(item: makeItem(row, try requireEntry(row.serverID)), shouldFetchContent: shouldFetch)
        } catch {
            throw reportFailure(error, kind: issueKind, target: target)
        }
    }

    /// `refused`: the move can't be done and `row` is returned unchanged,
    /// which makes the system put the item back.
    private func move(
        _ row: StoredItem,
        entry: ServerEntry,
        to newParentID: SyncItemID?,
        name newName: String?
    ) async throws -> (row: StoredItem, refused: Bool) {
        guard let currentParent = row.parentRowID else { return (row, false) }
        let name = newName ?? row.name
        let targetParent: StoredItem
        if let newParentID {
            if case (.root, .umbrella) = (newParentID, domain) {
                // Can't put items beside server folders; undo the move.
                return (row, false)
            }
            let (targetEntry, parent) = try resolveDirectory(newParentID)
            guard targetEntry.config.id == entry.config.id else {
                // Returning the item where it was makes the system undo the
                // move; an error would be retried forever. Say why.
                // TODO: cross-server moves (copy, then delete the source).
                hooks.issue(SyncIssue(
                    serverID: entry.config.id,
                    path: row.path,
                    kind: .rename,
                    reason: "Items can't be moved between servers. Copy them instead (hold Option while dragging)."
                ))
                return (row, true)
            }
            targetParent = parent
        } else {
            targetParent = try requireRow(currentParent)
        }
        let newPath = RemotePath.appending(name, to: targetParent.path)
        guard newPath != row.path else { return (row, false) }

        // The folder itself too: a scan of it (or below it) mid-rename sees
        // it vanish.
        let folders = [currentParent, targetParent.rowID] + (row.kind == .directory ? [row.rowID] : [])
        beginMutation(folders)
        defer { endMutation(folders) }
        do {
            try await remote(entry) { try await $0.rename(row.path, to: newPath) }
        } catch RemoteError.alreadyExists {
            throw SyncError.filenameCollision
        } catch RemoteError.notFound {
            try? store.delete(rowID: row.rowID)
            scheduleSignal()
            throw SyncError.noSuchItem
        }
        noteActivity(rowID: targetParent.rowID, serverID: entry.config.id, at: clock())
        return (try store.move(rowID: row.rowID, toParent: targetParent.rowID, newName: name), false)
    }

    private func upload(
        _ contents: URL,
        over row: StoredItem,
        entry: ServerEntry,
        baseContentVersion: Data?,
        progress: TransferProgress?
    ) async throws -> (StoredItem, Bool) {
        guard let parentRowID = row.parentRowID else { return (row, false) }
        let parent = try requireRow(parentRowID)
        beginMutation([parent.rowID])
        defer { endMutation([parent.rowID]) }

        if let base = baseContentVersion, let current = try await statIfExists(entry, row.path), current.kind == .file,
           SyncItem.contentVersion(kind: .file, size: current.size, modifiedAt: current.modifiedAt) != base {
            // The server copy changed since this edit started. Keep both:
            // the edit goes up as a conflict copy, and the system
            // downloads the server version.
            let conflictName = try await saveConflictCopy(contents, of: row.name, in: parent, entry: entry, progress: progress)
            let refreshed = try store.upsert(parentRowID: parent.rowID, item: current)
            scheduleSignal()
            hooks.issue(SyncIssue(
                serverID: entry.config.id,
                path: row.path,
                kind: .conflict,
                reason: "Changed on the server while you were editing it. Your version was saved as “\(conflictName)”."
            ))
            return (refreshed, true)
        }

        let uploaded = try await remote(entry) { try await $0.upload(from: contents, to: row.path, progress: progress) }
        guard let now = try store.item(rowID: row.rowID), now.path == row.path, let currentParent = now.parentRowID else {
            // Moved or deleted while uploading. The next scan reconciles.
            return (row, false)
        }
        return (try store.upsert(parentRowID: currentParent, item: uploaded), false)
    }

    static func conflictName(for name: String, at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: date)
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let suffix = " (conflict \(stamp))"
        if ext.isEmpty || base.isEmpty { return name + suffix }
        return "\(base)\(suffix).\(ext)"
    }

    // MARK: - Delete

    public func deleteItem(_ id: SyncItemID, baseContentVersion: Data?, recursive: Bool) async throws {
        try requireConfigured()
        var target: IssueTarget?
        do {
            switch id {
            case .root, .workingSet:
                throw SyncError.deletionRejected(reason: nil)
            case .server:
                throw SyncError.deletionRejected(reason: "To remove a server, use Moor's settings.")
            case .row(let rowID):
                // Unknown items are already gone, which is what was asked.
                guard let row = try store.item(rowID: rowID), let entry = servers[row.serverID] else { return }
                if row.isServerRoot { throw SyncError.deletionRejected(reason: nil) }
                if let reason = hooks.protectionReason(entry.config.id, row.path) {
                    hooks.protectedDeleteAttempted(entry.config.id, row.path, reason)
                    throw SyncError.deletionRejected(reason: reason)
                }
                if let parent = row.parentRowID {
                    noteActivity(rowID: parent, serverID: entry.config.id, at: clock())
                }
                target = IssueTarget(serverID: entry.config.id, path: row.path)
                let folders = [row.parentRowID, row.kind == .directory ? row.rowID : nil].compactMap { $0 }
                beginMutation(folders)
                defer { endMutation(folders) }
                do {
                    try await removeRemote(row, entry: entry, baseContentVersion: baseContentVersion, recursive: recursive)
                } catch RemoteError.notFound {
                    // Already gone on the server.
                }
                scheduler.untrack(rowID: row.rowID)
                if try store.item(rowID: row.rowID) != nil {
                    try store.delete(rowID: row.rowID)
                }
                reportResolved(target)
            }
        } catch {
            throw reportFailure(error, kind: .delete, target: target)
        }
    }

    private func removeRemote(_ row: StoredItem, entry: ServerEntry, baseContentVersion: Data?, recursive: Bool) async throws {
        switch row.kind {
        case .directory:
            if recursive {
                try await remote(entry) { try await $0.removeRecursively(row.path) }
            } else {
                do {
                    try await remote(entry) { try await $0.removeDirectory(row.path) }
                } catch RemoteError.notEmpty {
                    throw SyncError.directoryNotEmpty
                }
            }
        case .file:
            if let base = baseContentVersion, let current = try await statIfExists(entry, row.path), current.kind == .file,
               SyncItem.contentVersion(kind: .file, size: current.size, modifiedAt: current.modifiedAt) != base,
               let parent = row.parentRowID {
                // Changed on the server since Finder last saw it. Refuse, so
                // the system brings back the newer version instead of
                // deleting work it never showed the user.
                _ = try store.upsert(parentRowID: parent, item: current)
                scheduleSignal()
                throw SyncError.deletionRejected(reason: "The file changed on the server.")
            }
            try await remote(entry) { try await $0.removeFile(row.path) }
        case .symlink, .other:
            try await remote(entry) { try await $0.removeFile(row.path) }
        }
    }
}
