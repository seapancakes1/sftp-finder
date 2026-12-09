import AppKit
import CryptoKit
import FileProvider
import os
import MoorCore

/// Builds and owns the sync engine for one domain, and connects it to the
/// rest of the system:
/// - connection records (shared Keychain, via `ConnectionStore`);
/// - one remote session pool per server;
/// - working-set signals and `signalErrorResolved` (NSFileProviderManager);
/// - shared state with the app (App Group): status out, rescan requests in;
/// - plugin delete protection.
final class ExtensionHost: @unchecked Sendable {
    let domain: NSFileProviderDomain
    let kind: SyncDomainKind
    let engine: SyncEngine

    private struct Pool {
        var fingerprint: String
        var fileSystem: any RemoteFileSystem
    }

    private struct State {
        var pools: [UUID: Pool] = [:]
        var lastReload: Date?
        /// Configuration revision as of the last successful reload.
        var loadedRevision: Int?
        var handledRescans: [UUID: Date] = [:]
        var readyTask: Task<Void, Never>?
        var retryTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        /// What the last heartbeat said, for the final one.
        var lastBeat: (watched: Int, next: Date?, locks: [String], since: Date)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let vault = CredentialVault()
    private let startedAt = Date()
    /// The index was created by this process (see `start`).
    private let indexIsNew: Bool

    /// Builds the remote file system for a connection.
    static var makeFileSystem: @Sendable (
        ServerConnection, @escaping @Sendable () throws -> ResolvedCredentials
    ) throws -> any RemoteFileSystem = { connection, credentials in
        try RemoteFileSystems.make(connection: connection, credentials: credentials)
    }

    init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.kind = SyncDomainKind(domainIdentifier: domain.identifier.rawValue) ?? .umbrella
        let store = Self.openStore(for: domain)
        self.indexIsNew = store.isNew
        let signaler = ManagerSignaler(domain: domain)
        let hooks = SyncEngineHooks(
            protectionReason: { serverID, path in Self.protectionReason(serverID: serverID, path: path) },
            protectedDeleteAttempted: { serverID, path, _ in Self.openDeleteRequest(serverID: serverID, path: path) },
            statusChanged: { serverID, status in SyncSharedState.publish(status, for: serverID) },
            issue: { issue in Self.recordIssue(issue) },
            issueResolved: { serverID, path in SyncFailureStore().clear(path: path, connectionID: serverID) }
        )
        let previous = SyncSharedState.heartbeat(domainID: domain.identifier.rawValue)
        let runningSince = previous?.runningSince(forProcessStartingAt: Date()) ?? Date()
        self.engine = SyncEngine(domain: kind, store: store, signaler: signaler, hooks: hooks, runningSince: runningSince)
    }

    /// Loads the configuration and starts polling. Every File Provider
    /// callback awaits `ready()` first, so none of them runs against an
    /// engine that doesn't know its servers yet.
    func start() {
        let task = Task { [self] in
            let loaded = await reloadConfiguration(force: true)
            await engine.start()
            if !loaded { retryConfigurationUntilLoaded() }
            if indexIsNew {
                // A new index (a reinstall, or a damaged one recreated) while
                // the system may still show items from the old one. The
                // system only asks for changes when signaled; asked now, it
                // gets an expired anchor (new epoch) and re-enumerates the
                // working set, dropping whatever the new index doesn't have.
                // Waits for the configuration: until then calls are refused.
                await readyForFreshEnumeration(loaded: loaded)
                await ManagerSignaler(domain: domain).signalWorkingSet()
                MoorLog.fileProvider.info("New index for \(self.domain.identifier.rawValue, privacy: .public): asked the system to re-enumerate")
            }
            await pruneOrphanedIndexes()
            if let manager = NSFileProviderManager(for: domain) {
                await MaterializedSetReader.refresh(manager: manager, engine: engine)
            }
            startHeartbeat()
        }
        state.withLock { $0.readyTask = task }
    }

    /// Returns once the engine has a configuration, retrying the load every
    /// few seconds if the first one failed.
    private func readyForFreshEnumeration(loaded: Bool) async {
        guard !loaded else { return }
        while !Task.isCancelled {
            if await engine.hasConfiguration { return }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Polling only runs while this process does, and the system may end an
    /// idle extension. The heartbeat lets the app notice that and wake it
    /// (see ExtensionWatchdog in the app).
    private func startHeartbeat() {
        let domainID = domain.identifier.rawValue
        let task = Task { [engine, state] in
            while !Task.isCancelled {
                let watched = await engine.watchedFolderCount
                let next = await engine.nextScanDate
                let locks = await engine.lockTargets().map { FileProviderItem.identifier(for: $0).rawValue }
                let since = await engine.runningSince
                state.withLock { $0.lastBeat = (watched, next, locks, since) }
                SyncSharedState.publishHeartbeat(domainID: domainID, watchedFolders: watched, nextScanAt: next,
                                                 lockTargets: locks, runningSince: since)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        state.withLock { $0.heartbeatTask = task }
    }

    /// The system is ending this instance: say so, with when the next poll
    /// is due, so the app wakes it then rather than guessing.
    private func publishFinalHeartbeat() {
        guard let beat = state.withLock({ $0.lastBeat }) else { return }
        SyncSharedState.publishHeartbeat(
            domainID: domain.identifier.rawValue,
            watchedFolders: beat.watched,
            nextScanAt: beat.next,
            lockTargets: beat.locks,
            runningSince: beat.since,
            at: .distantPast
        )
    }

    /// The server list can be unreadable at launch (a Mac that hasn't been
    /// unlocked since boot, or items saved with an older access class).
    /// Until it loads, the engine refuses calls as retryable; keep trying.
    private func retryConfigurationUntilLoaded() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                if await self.reloadConfiguration(force: true) { return }
            }
        }
        state.withLock { $0.retryTask = task }
    }

    func ready() async -> SyncEngine {
        let task = state.withLock { $0.readyTask }
        await task?.value
        return engine
    }

    func shutdown() {
        state.withLock {
            $0.retryTask?.cancel()
            $0.heartbeatTask?.cancel()
        }
        publishFinalHeartbeat()
        Task { [engine] in await engine.stop() }
        let pools = state.withLock { state -> [Pool] in
            let all = Array(state.pools.values)
            state.pools.removeAll()
            return all
        }
        Task {
            for pool in pools { await Self.retire(pool.fileSystem) }
        }
    }

    /// Called at the start of every working-set enumeration: the app signals
    /// the working set after it changes settings or requests a rescan.
    func prepareForWorkingSet() async {
        _ = await ready()
        await reloadConfiguration(force: false)
        await consumeRescanRequests()
    }

    // MARK: - Store

    private static func openStore(for domain: NSFileProviderDomain) -> MetadataStore {
        for directory in storeDirectories(for: domain) {
            do {
                // SQLite won't create missing parents.
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                MoorLog.fileProvider.error("Can't create \(directory.path, privacy: .public): \(String(describing: error), privacy: .public)")
                continue
            }
            let url = directory.appendingPathComponent("metadata-v2.sqlite")
            do {
                return try MetadataStore(url: url)
            } catch {
                // A damaged index is only a cache of the server. Start over;
                // the new epoch makes the system re-enumerate.
                MoorLog.fileProvider.error("Metadata store at \(url.path, privacy: .public) unusable, recreating: \(String(describing: error), privacy: .public)")
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
                }
                do {
                    return try MetadataStore(url: url)
                } catch {
                    MoorLog.fileProvider.error("Metadata store at \(url.path, privacy: .public) still unusable: \(String(describing: error), privacy: .public)")
                }
            }
        }
        MoorLog.fileProvider.error("No usable location for the metadata store; keeping it in memory")
        do {
            return try MetadataStore(url: nil)
        } catch {
            // An in-memory SQLite database failing to open means the process
            // is out of memory; nothing sensible remains to do.
            fatalError("Couldn't open an in-memory metadata store: \(error)")
        }
    }

    /// The extension's own container. The system's per-domain state
    /// directory would be removed with the domain, but on macOS 26 the
    /// extension was refused permission to create files in it (seen while
    /// the screen was locked), and moving between the two would start a new
    /// epoch each time, so the index lives in one predictable place.
    private static func storeDirectories(for domain: NSFileProviderDomain) -> [URL] {
        guard let root = indexRoot else { return [] }
        return [root.appendingPathComponent(indexFolderName(domain.identifier.rawValue), isDirectory: true)]
    }

    private static var indexRoot: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Moor/Index", isDirectory: true)
    }

    private static func indexFolderName(_ domainIdentifier: String) -> String {
        domainIdentifier.replacingOccurrences(of: "/", with: "_")
    }

    /// Deletes the indexes of domains that no longer exist (a server moved
    /// back under the umbrella, or removed). Only the umbrella host runs it.
    private func pruneOrphanedIndexes() async {
        guard case .umbrella = kind, let root = Self.indexRoot else { return }
        // Folders first, then domains: a folder that exists by now belongs
        // to a domain that already exists, so a domain added meanwhile can't
        // lose its fresh index. Recently touched folders are left alone too.
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let domains: [NSFileProviderDomain]
        do {
            domains = try await NSFileProviderManager.domains()
        } catch {
            return
        }
        let live = Set(domains.map { Self.indexFolderName($0.identifier.rawValue) })
        let cutoff = Date().addingTimeInterval(-10 * 60)
        for folder in folders where !live.contains(folder) {
            let url = root.appendingPathComponent(folder)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
            guard modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: url)
            MoorLog.fileProvider.info("Removed the index of a domain that no longer exists: \(folder, privacy: .public)")
        }
    }

    // MARK: - Configuration

    /// Returns false when the server list couldn't be read.
    @discardableResult
    func reloadConfiguration(force: Bool) async -> Bool {
        let now = Date()
        let revision = SyncSharedState.configurationRevision()
        let shouldRun = state.withLock { state -> Bool in
            if !force, let last = state.lastReload {
                let age = now.timeIntervalSince(last)
                if state.loadedRevision == revision {
                    // Nothing saved since the last load: skip the Keychain,
                    // except for a periodic recheck.
                    if age < 60 { return false }
                } else if state.loadedRevision == nil, age < 3 {
                    // The last load couldn't read every server's
                    // credentials; don't hit the Keychain on every request.
                    return false
                }
                // Otherwise something was saved since: load it now, so a
                // server added a moment ago is known to the next request.
            }
            state.lastReload = now
            return true
        }
        guard shouldRun else { return true }

        let connections: [ServerConnection]
        do {
            connections = try ConnectionStore().load()
        } catch {
            // Never treat an unreadable list as an empty one: that would
            // delete every server folder from Finder.
            MoorLog.fileProvider.error("Couldn't read connections: \(String(describing: error), privacy: .public)")
            return false
        }
        let relevant = connections.filter { connection in
            switch kind {
            case .umbrella: return connection.finderPresentation == .umbrella
            case .single(let id): return connection.id == id
            }
        }

        var servers: [SyncServer] = []
        var restoredStatuses: [UUID: ServerSyncStatus] = [:]
        var fileSystems: [UUID: any RemoteFileSystem] = [:]
        var retired: [any RemoteFileSystem] = []
        var allBuilt = true
        for connection in relevant {
            let fingerprint = Self.fingerprint(of: connection)
            let existing = state.withLock { $0.pools[connection.id] }
            if let existing, existing.fingerprint == fingerprint {
                fileSystems[connection.id] = existing.fileSystem
            } else {
                let (fileSystem, built) = buildFileSystem(for: connection)
                fileSystems[connection.id] = fileSystem
                if let cleaning = fileSystem as? any TemporaryCleanupRetrying {
                    // Upload temporaries a dead connection left behind are
                    // removed once the server answers, even by a later
                    // process.
                    let serverID = connection.id
                    await cleaning.setPendingCleanups(SyncSharedState.pendingCleanups(for: serverID)) { pending in
                        SyncSharedState.setPendingCleanups(pending, for: serverID)
                    }
                }
                if let cooling = fileSystem as? any SignInCooldownFileSystem {
                    // A login the server rejected keeps its cooldown across
                    // relaunches (the system ends an idle extension within
                    // seconds), so a bad password isn't retried on each wake.
                    let serverID = connection.id
                    await cooling.setSignInRejectionHandler { error, at in
                        if let rejection = SyncSharedState.SignInRejection(error, at: at, settingsFingerprint: fingerprint) {
                            SyncSharedState.recordSignInRejection(rejection, for: serverID)
                        }
                    }
                    if existing == nil, let rejection = SyncSharedState.signInRejection(for: serverID),
                       rejection.settingsFingerprint == fingerprint {
                        await cooling.restoreSignInFailure(rejection.error, failedAt: rejection.at)
                    }
                }
                // What the last process published, if the settings haven't
                // changed since, so Finder keeps showing a known problem.
                if existing == nil, let last = SyncSharedState.status(for: connection.id),
                   last.settingsFingerprint == fingerprint {
                    restoredStatuses[connection.id] = last
                }
                // A build that failed (e.g. the Keychain wasn't readable yet)
                // gets no fingerprint, so the next reload tries again.
                let recorded = built ? fingerprint : ""
                if !built { allBuilt = false }
                state.withLock { $0.pools[connection.id] = Pool(fingerprint: recorded, fileSystem: fileSystem) }
                if let existing { retired.append(existing.fileSystem) }
            }
            servers.append(SyncServer(
                id: connection.id,
                displayName: connection.nickname,
                rootPath: connection.defaultRemotePath.map(RemotePath.normalizeUserInput) ?? RemotePath.rootPath,
                settingsFingerprint: fingerprint
            ))
        }
        let keep = Set(relevant.map(\.id))
        retired += state.withLock { state -> [any RemoteFileSystem] in
            let gone = state.pools.filter { !keep.contains($0.key) }
            for id in gone.keys { state.pools.removeValue(forKey: id) }
            return gone.values.map(\.fileSystem)
        }

        do {
            try await engine.configure(servers: servers, fileSystems: fileSystems, restoredStatuses: restoredStatuses)
            MoorLog.fileProvider.info("Configured \(servers.count, privacy: .public) server(s) for \(self.domain.identifier.rawValue, privacy: .public)")
        } catch {
            MoorLog.fileProvider.error("configure failed: \(String(describing: error), privacy: .public)")
            state.withLock { $0.loadedRevision = nil }
            for fileSystem in retired { await Self.retire(fileSystem) }
            return false
        }
        for fileSystem in retired {
            await Self.retire(fileSystem)
        }
        // A server whose credentials couldn't be read keeps the revision
        // unset, so the next request tries again instead of waiting a minute.
        let loaded: Int? = allBuilt ? revision : nil
        state.withLock { $0.loadedRevision = loaded }
        return true
    }

    /// Credentials are read on every connect (SFTP), so a Keychain that's
    /// still locked at launch only delays the first connect.
    private func buildFileSystem(for connection: ServerConnection) -> (any RemoteFileSystem, built: Bool) {
        let vault = self.vault
        do {
            let fileSystem = try Self.makeFileSystem(connection) { try vault.resolve(for: connection) }
            return (fileSystem, true)
        } catch let error as RemoteError {
            return (UnavailableFileSystem(error: error), false)
        } catch {
            MoorLog.fileProvider.error("Couldn't build sessions for \(connection.id, privacy: .public): \(String(describing: error), privacy: .public)")
            return (UnavailableFileSystem(error: .authenticationFailed("Moor couldn't read this server's saved credentials.")), false)
        }
    }

    /// Everything that requires new sessions when it changes. Nickname and
    /// remote path aren't included; the engine handles those changes itself.
    /// Hashed, because it's saved with the published status.
    private static func fingerprint(of connection: ServerConnection) -> String {
        let revision = SyncSharedState.credentialRevision(serverID: connection.id)
        let settings = [
            connection.networkProtocol.rawValue,
            connection.host,
            String(connection.port),
            connection.username,
            String(describing: connection.authentication),
            String(revision)
        ].joined(separator: "|")
        return SHA256.hash(data: Data(settings.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func retire(_ fileSystem: any RemoteFileSystem) async {
        if let closable = fileSystem as? any ClosableRemoteFileSystem {
            await closable.shutdown()
        }
    }

    /// For "Try Connecting Now": forgets connect backoff so the next call
    /// dials at once. Sign-in cooldowns are cleared too, but the action is
    /// only offered while a server is offline, not when sign-in failed.
    func resetConnectionBackoff(serverIDs: [UUID]) async {
        let fileSystems = state.withLock { state in serverIDs.compactMap { state.pools[$0]?.fileSystem } }
        for fileSystem in fileSystems {
            if let cooling = fileSystem as? any SignInCooldownFileSystem { await cooling.resetFailures() }
        }
    }

    // MARK: - Rescan requests

    private func consumeRescanRequests() async {
        let ids = state.withLock { Array($0.pools.keys) }
        var any = false
        for id in ids {
            guard let request = SyncSharedState.rescanRequest(for: id) else { continue }
            // A request from before this process started was most likely
            // what launched it; honour anything from the last minute.
            let handledUpTo = state.withLock { $0.handledRescans[id] } ?? startedAt.addingTimeInterval(-60)
            guard request.requestedAt > handledUpTo else { continue }
            state.withLock { $0.handledRescans[id] = request.requestedAt }
            any = true
            // Someone asked (the app's Refresh, or "Try Now" in Finder):
            // don't make them wait out connect backoff. A server that
            // refused the sign-in keeps its cooldown.
            if await engine.status(of: id)?.health == .offline {
                await resetConnectionBackoff(serverIDs: [id])
            }
            if request.paths.isEmpty {
                await engine.requestRescan(serverID: id, path: nil)
            } else {
                for path in request.paths {
                    await engine.requestRescan(serverID: id, path: path)
                }
            }
        }
        if any { await engine.tick() }
    }

    // MARK: - Delete protection

    private static func protectionReason(serverID: UUID, path: String) -> String? {
        let registry = ProtectedPathRegistry()
        let enabled = PluginEnabledStore()
        let active = registry.protectedPaths(connectionID: serverID)
            .filter { enabled.isEnabled(pluginID: $0.pluginID, default: true) }
        guard let match = ProtectedPathMatcher.match(deletePath: path, against: active) else { return nil }
        return "Moor is protecting “\(match.humanName)”. Open Moor to delete it safely."
    }

    /// Hands a refused delete to the app's guided flow (backup, then delete).
    /// The user just tried to delete something, so bringing Moor forward is
    /// expected here.
    private     /// Puts a sync problem in the app's Sync Issues list.
    static func recordIssue(_ issue: SyncIssue) {
        let kind: SyncFailure.Kind
        switch issue.kind {
        case .upload: kind = .create
        case .update: kind = .modify
        case .rename: kind = .rename
        case .delete: kind = .delete
        case .conflict: kind = .conflict
        }
        SyncFailureStore().record(
            SyncFailure(kind: kind, path: issue.path, filename: issue.filename, reason: issue.reason),
            connectionID: issue.serverID
        )
    }

static func openDeleteRequest(serverID: UUID, path: String) {
        let registry = ProtectedPathRegistry()
        let match = ProtectedPathMatcher.match(deletePath: path, against: registry.protectedPaths(connectionID: serverID))
        var components = URLComponents()
        components.scheme = "moor"
        components.host = "delete-request"
        components.queryItems = [
            URLQueryItem(name: "server", value: serverID.uuidString),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "reason", value: match?.reason ?? "")
        ]
        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }
}

/// `SyncSignaling` backed by `NSFileProviderManager`.
struct ManagerSignaler: SyncSignaling {
    let domain: NSFileProviderDomain

    func signalWorkingSet() async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        do {
            try await manager.signalEnumerator(for: .workingSet)
        } catch {
            MoorLog.fileProvider.error("signal(workingSet) failed: \(String(describing: error), privacy: .public)")
        }
    }

    func signalErrorsResolved() async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        for code in [NSFileProviderError.Code.serverUnreachable, .notAuthenticated, .cannotSynchronize] {
            do {
                try await manager.signalErrorResolved(NSFileProviderError(code))
            } catch {
                MoorLog.fileProvider.error("signalErrorResolved(\(code.rawValue, privacy: .public)) failed: \(String(describing: error), privacy: .public)")
            }
        }
        await signalWorkingSet()
    }
}

