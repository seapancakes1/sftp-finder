import Foundation
import Combine
import AppKit
import MoorCore
import MoorMinecraft

@MainActor
final class ConnectionListViewModel: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var addConnectionRequested: Bool = false
    @Published var editingConnection: ServerConnection?
    @Published var statuses: [UUID: ConnectionStatus] = [:]
    @Published var showOnboarding: Bool = false
    @Published var pendingSelection: UUID?
    /// Bumped whenever a `ServerTypeDetector` writes new state. Views that
    /// render plugin-contributed badges/sections observe this to re-query.
    @Published var detectionVersion: Int = 0
    /// Set when the File Provider extension rejects a protected delete and
    /// deep-links back via `moor://delete-request`. Drives the
    /// `DeleteRemoteFolderSheet` presentation.
    @Published var pendingDeleteRequest: DeleteRemoteFolderRequest?
    /// Set when a plugin claims a file drop on a connection's detail view.
    /// Drives whichever sheet corresponds to the action's `kind` (e.g.
    /// `ModpackInstallSheet` for `.installModpack`).
    @Published var pendingDropAction: ConnectionDropAction?
    /// Set when a background scan transitions to `.results` — that's the
    /// moment the user sees the sheet. Listing/scanning phases run in the
    /// background with only a lightweight inline progress indicator.
    @Published var pendingScanMods: ScanModsRequest?
    /// Parallel to `pendingScanMods` for the `plugins/` folder. Driven by
    /// `ScanPluginsModel` the same way.
    @Published var pendingScanPlugins: ScanPluginsRequest?
    /// Set when the user opens Server Configs. Driven by
    /// `ConfigExplorerModel`; sheet dismisses tear down the active model.
    @Published var pendingConfigEditor: ConfigEditorRequest?
    /// Set when the user opens Server Logs. Non-intrusive — no
    /// background polling; user-triggered refresh only.
    @Published var pendingLogs: LogsRequest?
    /// Live logs models, keyed by connection. Persist across sheet
    /// dismissal so re-opening keeps the user's search + filter state.
    @Published var activeLogs: [UUID: LogsViewerModel] = [:]
    /// Set when the user opens Export World. Drives a sheet keyed on
    /// connectionID; the model is looked up from `activeWorldExports`.
    @Published var pendingWorldExport: WorldExportRequest?
    /// Live world-export models, keyed by connection. Persist across
    /// sheet dismissal so a long-running export survives an accidental
    /// close.
    @Published var activeWorldExports: [UUID: WorldExportModel] = [:]
    /// Set when any server-mutating flow wants the user to acknowledge a
    /// restart-advisory before proceeding. Drives the single-sheet flow in
    /// `MoorApp`. The request carries a closure captured in the caller's
    /// scope so the advisory can fire the real work after the user hits
    /// Continue — keeps the VM out of per-flow branching.
    @Published var pendingAdvisory: AdvisoryRequest?

    /// Wrapper that pairs a public `RestartAdvisory.Request` with the
    /// caller's "go ahead" closure. The closure is called on the main
    /// actor after the user hits Continue (or immediately when the
    /// advisory is suppressed for the session).
    struct AdvisoryRequest: Identifiable, Equatable {
        let request: MoorCore.RestartAdvisory.Request
        let onProceed: @MainActor () -> Void

        var id: UUID { request.id }

        static func == (lhs: AdvisoryRequest, rhs: AdvisoryRequest) -> Bool {
            lhs.request == rhs.request
        }
    }

    /// Session-scoped suppression set for advisories. Lives on the VM so a
    /// single instance is shared across every surface that calls
    /// `requestAdvisory(...)`.
    let advisoryStore = RestartAdvisoryStore()
    /// Per-connection scan models that are either currently listing +
    /// scanning in the background, or sitting at `.results` waiting for
    /// the user to open the sheet, or mid-apply. Persist across sheet
    /// dismissal so re-opening the sheet picks up where we left off.
    /// Removed after `.done` / `.failed` / explicit cancel.
    @Published var activeScans: [UUID: ScanModsModel] = [:]
    /// Combine subscriptions watching each active scan's `phase`. Keyed by
    /// connection ID so we can tear down cleanly when a scan wraps.
    private var scanPhaseSubscriptions: [UUID: AnyCancellable] = [:]
    /// Parallel to `activeScans` for the plugins-folder scan. Kept
    /// separate so a user can run scan-mods and scan-plugins on the
    /// same connection concurrently (they're reading different folders).
    @Published var activePluginScans: [UUID: ScanPluginsModel] = [:]
    private var pluginScanPhaseSubscriptions: [UUID: AnyCancellable] = [:]
    /// Live Config Explorer models, keyed by connection ID so the sheet
    /// can be dismissed + reopened without losing unsaved edits.
    @Published var activeConfigEditors: [UUID: ConfigExplorerModel] = [:]
    /// Live Jar Upload models, keyed by connection ID. Must live here
    /// rather than inline in the sheet closure — SwiftUI re-evaluates
    /// `.sheet(item:)` closures on ANY parent re-render, so inline
    /// construction would silently swap in a fresh model mid-flight
    /// and the upload pipeline would appear to hang forever.
    @Published var activeJarUploads: [UUID: JarUploadModel] = [:]
    /// Same story for Modpack installs — inline construction in the
    /// sheet closure would defeat the in-flight download/install task.
    @Published var activeModpackInstalls: [UUID: ModpackInstallModel] = [:]
    /// Set when the user clicks "Set Minecraft folder…". Drives
    /// `ManualMCFolderSheet`.
    @Published var pendingManualMCFolder: ManualMCFolderRequest?

    /// Identifies a user intent to scan a connection's mods folder. Fresh
    /// ID per request so re-opening the sheet works reliably.
    struct ScanModsRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    struct ScanPluginsRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    struct ConfigEditorRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    struct LogsRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    struct WorldExportRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    struct ManualMCFolderRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
    }

    /// Identifies a user intent to delete a protected remote folder. Created
    /// from the `moor://delete-request` URL or, in future, from an in-app
    /// action. Includes the reason string supplied by the extension so the
    /// sheet can surface "what this folder contains" without re-reading the
    /// `ProtectedPathRegistry`.
    struct DeleteRemoteFolderRequest: Identifiable, Equatable {
        let id: UUID = UUID()
        let connectionID: UUID
        let path: String
        let humanName: String
        let reason: String
        let requiresTypedConfirmation: Bool
    }

    let manager: ConnectionManager
    let vault: CredentialVault
    let domains: DomainManager
    let notifications = NotificationService()
    private let syncFailureStore = SyncFailureStore()
    private var freshnessTimer: AnyCancellable?
    private let extensionWatchdog = ExtensionWatchdog()
    private let serverNotifier = ServerNotifier(role: .app)

    /// Bumped whenever a sync-failure URL lands or the freshness ticker
    /// fires. Views observing this re-read `SyncFailureStore`.
    @Published var syncFailureVersion: Int = 0
    /// Bumped on the freshness ticker. Drives "Last synced 2m ago"
    /// relative-time labels in detail view + sidebar.
    @Published var freshnessTick: Int = 0

    init(
        manager: ConnectionManager,
        vault: CredentialVault = CredentialVault(),
        domains: DomainManager = DomainManager()
    ) {
        self.manager = manager
        self.vault = vault
        self.domains = domains
        // Fire a refresh on construction so the Moor domain gets
        // migrated (post bundle-id rename) and every saved connection
        // is probed up front — without this, a menu-bar-only launch
        // with the main window closed never triggers `refresh()`, and
        // Finder's Moor folder shows unbadged server icons until the
        // user opens the window.
        Task { [weak self] in
            await self?.refresh()
        }
        // Re-reads the sync status the extension publishes to the App Group
        // (health, last contact) and keeps relative-time labels current.
        // Cheap: it only bumps two integers; views re-read on change.
        freshnessTimer = Timer.publish(every: 10, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.freshnessTick &+= 1
                self?.syncFailureVersion &+= 1
                self?.notifyNewSyncIssues()
                self?.extensionWatchdog.check()
                self?.serverNotifier.check()
            }
        // `Moor --cli add/remove` edits the saved list from another process.
        ConnectionChangeNotifier.observe { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
        // Keychain items saved by older versions can only be upgraded while
        // the Mac is unlocked; refresh() retries the upgrade, then signals
        // the extension, which may be waiting to read its server list.
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    private var unlockObserver: NSObjectProtocol?

    convenience init() {
        // ConnectionStore lives in the shared Keychain access group — same
        // cross-process channel credentials already flow through.
        let store = (try? ConnectionStore()) ?? ConnectionStore(keychain: KeychainStore())
        self.init(manager: PersistentConnectionManager(store: store))
    }

    private var refreshTask: Task<Void, Never>?

    /// Reloads the connection list and makes sure the File Provider domains
    /// match it. Concurrent callers (several fire at launch) share one run.
    /// It never logs in to servers: the extension owns server health and
    /// publishes it (`SyncSharedState`), so there's no per-launch login storm.
    func refresh() async {
        if let running = refreshTask {
            await running.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // Retried on every refresh: it only works while unlocked.
            await Task.detached { KeychainStore().upgradeAccessibility() }.value
            self.connections = await self.manager.list()
            await self.bootstrapDomainsOnce()
            await self.syncDomains()
            self.freshnessTick &+= 1
            self.refreshStaleDetectionCaches()
            self.scheduleBackgroundUpdateChecks()
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    /// Registers or removes per-server Finder locations to match
    /// `finderPresentation`, then asks every extension to reload settings.
    private func syncDomains() async {
        do {
            try await domains.syncDomains(connections: connections)
        } catch {
            MoorLog.app.error("syncDomains failed: \(String(describing: error), privacy: .public)")
        }
        await domains.signalMoorRootRefresh()
    }

    // MARK: - Background mod update check (M10)

    /// Pseudo-plugin ID used when writing `ModUpdateSnapshot` into
    /// `PluginStateStore`. Kept alongside the real Minecraft state so
    /// clearing a connection's detection also wipes its update counts.
    static let modUpdatePluginID = "\(MoorMinecraftPlugin.pluginID).updateChecker"

    /// Bumped whenever a background update check writes a new snapshot.
    /// Views observing this get a fresh read of `PluginStateStore`. Same
    /// pattern as `detectionVersion` — cheap throw-away signal.
    @Published var updateCheckVersion: Int = 0

    /// Read-accessor — views use this to render or hide the sidebar
    /// badge + detail banner consistently. SettingsView binds to the
    /// same UserDefaults key via `@AppStorage` for writes; VM reads
    /// directly to avoid dragging SwiftUI into this file.
    var updateCheckerEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.updateCheckerEnabledKey) as? Bool ?? true
    }
    static let updateCheckerEnabledKey = "moor.updateChecker.enabled"

    /// Walks every connection and kicks off a background update check
    /// when:
    ///   - the feature is enabled globally, AND
    ///   - the connection has a cached `MinecraftDetection` (can't
    ///     check a server whose MC root we don't know), AND
    ///   - no snapshot exists yet OR the existing snapshot is stale
    ///     (older than `ModUpdateSnapshot.minRecheckInterval`).
    /// Fire-and-forget; throttled to 2 concurrent checks.
    private func scheduleBackgroundUpdateChecks() {
        guard updateCheckerEnabled else { return }
        let stateStore = PluginStateStore()
        let candidates = connections.filter { connection in
            guard stateStore.read(
                MinecraftDetection.self,
                pluginID: MoorMinecraftPlugin.pluginID,
                connectionID: connection.id
            ) != nil else { return false }
            let existing = stateStore.read(
                ModUpdateSnapshot.self,
                pluginID: Self.modUpdatePluginID,
                connectionID: connection.id
            )
            guard let existing else { return true }
            return existing.isStale()
        }
        guard !candidates.isEmpty else { return }
        MoorLog.app.info(
            "Scheduling update checks for \(candidates.count, privacy: .public) connection(s)"
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runBackgroundUpdateChecks(targets: candidates, limit: 2)
        }
    }

    private func runBackgroundUpdateChecks(
        targets: [ServerConnection],
        limit: Int
    ) async {
        let checker = ModUpdateChecker()
        let stateStore = PluginStateStore()
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            let initial = min(limit, targets.count)
            for _ in 0..<initial {
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.runOneUpdateCheck(
                        connection: conn,
                        checker: checker,
                        stateStore: stateStore
                    )
                }
            }
            for await _ in group {
                guard index < targets.count else { continue }
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.runOneUpdateCheck(
                        connection: conn,
                        checker: checker,
                        stateStore: stateStore
                    )
                }
            }
        }
    }

    private func runOneUpdateCheck(
        connection: ServerConnection,
        checker: ModUpdateChecker,
        stateStore: PluginStateStore
    ) async {
        guard let detection = stateStore.read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        ) else { return }
        guard let credentials = try? vault.resolve(for: connection) else { return }
        let snapshot = await checker.check(
            connection: connection,
            credentials: credentials,
            knownHosts: knownHosts,
            detection: detection,
            cache: scanCache(for: connection.id)
        )
        try? stateStore.write(
            snapshot,
            pluginID: Self.modUpdatePluginID,
            connectionID: connection.id
        )
        updateCheckVersion &+= 1
    }

    // MARK: - Scan cache (shared between Scan Mods + background checker)

    /// Per-connection classification cache. A single instance backs
    /// both the interactive Scan Mods flow and the background
    /// `ModUpdateChecker` so re-scanning a jar whose bytes didn't
    /// change (filename + size match) skips the SFTP stream-hash +
    /// Modrinth lookup entirely.
    private var scanCaches: [UUID: ScanResultCache] = [:]
    func scanCache(for connectionID: UUID) -> ScanResultCache {
        if let existing = scanCaches[connectionID] { return existing }
        let cache = ScanResultCache()
        scanCaches[connectionID] = cache
        return cache
    }

    // MARK: - Update banner dismissal

    /// Per-connection timestamp of the most recent update-snapshot the
    /// user dismissed. The banner + sidebar badge hide themselves when
    /// `snapshot.checkedAt <= dismissedAt`. A fresher snapshot (with a
    /// later `checkedAt`) naturally re-surfaces both.
    ///
    /// Stored in `UserDefaults` so dismissal survives app relaunch —
    /// the alternative (session-only) would re-nag users on every
    /// launch.
    private static let updateDismissalKey = "moor.updateChecker.dismissed"

    /// Removes the given paths from the saved update snapshot after a
    /// successful apply. Called from ScanModsModel's success callback
    /// so the banner + badge clear immediately, rather than waiting
    /// 22h for the next background check. When all paths get pruned,
    /// the snapshot effectively has `updateCount == 0` and both
    /// surfaces hide themselves.
    func pruneUpdateSnapshot(successfulPaths: [String], connectionID: UUID) {
        let store = PluginStateStore()
        guard let snapshot = store.read(
            ModUpdateSnapshot.self,
            pluginID: Self.modUpdatePluginID,
            connectionID: connectionID
        ) else { return }
        let applied = Set(successfulPaths)
        let remaining = snapshot.updatedFiles.filter { !applied.contains($0) }
        let pruned = ModUpdateSnapshot(
            connectionID: snapshot.connectionID,
            checkedAt: snapshot.checkedAt,
            updatedFiles: remaining,
            succeeded: snapshot.succeeded,
            errorMessage: snapshot.errorMessage
        )
        try? store.write(
            pruned,
            pluginID: Self.modUpdatePluginID,
            connectionID: connectionID
        )
        updateCheckVersion &+= 1
    }

    func dismissUpdateBanner(for connectionID: UUID, snapshotCheckedAt: Date) {
        var map = (UserDefaults.standard.dictionary(forKey: Self.updateDismissalKey) as? [String: Double]) ?? [:]
        map[connectionID.uuidString] = snapshotCheckedAt.timeIntervalSince1970
        UserDefaults.standard.set(map, forKey: Self.updateDismissalKey)
        // Bump the version counter so the detail view + sidebar
        // re-read and hide themselves immediately.
        updateCheckVersion &+= 1
    }

    private func dismissedBannerDate(for connectionID: UUID) -> Date? {
        let map = (UserDefaults.standard.dictionary(forKey: Self.updateDismissalKey) as? [String: Double]) ?? [:]
        guard let ts = map[connectionID.uuidString] else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    /// Reads the latest snapshot for a connection, if any. Safe to call
    /// from any view body — just a `UserDefaults` hit. Returns nil when
    /// the feature is disabled, when no check has run, or when the
    /// current snapshot was dismissed by the user (survives relaunch).
    func modUpdateSnapshot(for connectionID: UUID) -> ModUpdateSnapshot? {
        guard updateCheckerEnabled else { return nil }
        guard let snapshot = PluginStateStore().read(
            ModUpdateSnapshot.self,
            pluginID: Self.modUpdatePluginID,
            connectionID: connectionID
        ) else { return nil }
        if let dismissed = dismissedBannerDate(for: connectionID),
           snapshot.checkedAt <= dismissed {
            return nil
        }
        return snapshot
    }

    /// Walks every connection and re-runs `detectServerTypes(for:)` for
    /// those whose cached `MinecraftDetection` was written by an older
    /// classifier (`schemaVersion < currentSchemaVersion`). Fire-and-
    /// forget; throttled to 2 concurrent re-detections so we don't dog-
    /// pile the servers on app boot. Noop for connections with no cached
    /// detection or a cache that's already current.
    ///
    /// Bumping `MinecraftDetection.currentSchemaVersion` is the signal
    /// that a server's old cache is stale — the sweep here is what
    /// actually refreshes it.
    private func refreshStaleDetectionCaches() {
        let stateStore = PluginStateStore()
        let stale = connections.filter { connection in
            guard let cached = stateStore.read(
                MinecraftDetection.self,
                pluginID: MoorMinecraftPlugin.pluginID,
                connectionID: connection.id
            ) else { return false }
            return cached.schemaVersion < MinecraftDetection.currentSchemaVersion
        }
        guard !stale.isEmpty else { return }
        MoorLog.app.info(
            "Refreshing \(stale.count, privacy: .public) stale Minecraft detection cache(s)"
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStaleDetectionRefresh(targets: stale, limit: 2)
        }
    }

    private func runStaleDetectionRefresh(
        targets: [ServerConnection],
        limit: Int
    ) async {
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            let initial = min(limit, targets.count)
            for _ in 0..<initial {
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.detectServerTypes(for: conn)
                }
            }
            for await _ in group {
                guard index < targets.count else { continue }
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.detectServerTypes(for: conn)
                }
            }
        }
    }

    // MARK: - Background status refresh

    /// Per-connection timestamp of the last background status check. Keeps us
    /// from re-testing a server we just tested on every window focus event.
    private var lastStatusCheckAt: [UUID: Date] = [:]
    private var inFlightStatusChecks: Set<UUID> = []
    private let statusCacheLifetime: TimeInterval = 120
    private let maxConcurrentStatusChecks = 3

    /// Kicks off status checks for every connection whose last check is stale
    /// (or missing). Fire-and-forget — status dots update as each check lands.
    /// Skips connections already being tested, and throttles per-connection so
    /// rapid `.active` scene-phase transitions don't re-hammer servers.
    /// Re-reads the extension's published status. Logging in to every
    /// server to check reachability is the extension's job now.
    func refreshAllStatuses(force: Bool = false) {
        freshnessTick &+= 1
        guard force else { return }
        let now = Date()
        let targets = connections.filter { conn in
            if inFlightStatusChecks.contains(conn.id) { return false }
            if force { return true }
            guard let last = lastStatusCheckAt[conn.id] else { return true }
            return now.timeIntervalSince(last) >= statusCacheLifetime
        }
        guard !targets.isEmpty else { return }
        for conn in targets { inFlightStatusChecks.insert(conn.id) }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStatusChecks(targets: targets, limit: self.maxConcurrentStatusChecks)
        }
    }

    private func runStatusChecks(targets: [ServerConnection], limit: Int) async {
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            let initial = min(limit, targets.count)
            for _ in 0..<initial {
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.performStatusCheck(connection: conn)
                }
            }
            for await _ in group {
                guard index < targets.count else { continue }
                let conn = targets[index]; index += 1
                group.addTask { @MainActor [weak self] in
                    await self?.performStatusCheck(connection: conn)
                }
            }
        }
    }

    private func performStatusCheck(connection: ServerConnection) async {
        _ = await testAndTrackConnection(connection, silent: true)
        lastStatusCheckAt[connection.id] = Date()
        inFlightStatusChecks.remove(connection.id)
    }

    func add(_ connection: ServerConnection, password: String?, passphrase: String?, privateKeyPEM: String? = nil) async throws {
        try storeSecrets(for: connection, password: password, passphrase: passphrase, privateKeyPEM: privateKeyPEM)
        try await manager.add(connection)
        SyncSharedState.bumpCredentialRevision(serverID: connection.id)
        // refresh() registers any own-location domain and signals every
        // extension to reload its server list.
        await refresh()
        // First-add auto-test: runs Test Connection in the background so
        // plugin ServerTypeDetectors (e.g. Minecraft) fire without the user
        // having to hit the button. Same path as a user-initiated test —
        // fire-and-forget; failures surface via the status dot.
        Task { @MainActor [weak self] in
            await self?.testAndTrackConnection(connection)
        }
    }

    func update(_ connection: ServerConnection, password: String?, passphrase: String?, privateKeyPEM: String? = nil) async throws {
        let previous = connections.first { $0.id == connection.id }
        try storeSecrets(for: connection, password: password, passphrase: passphrase, privateKeyPEM: privateKeyPEM)
        if case .password = connection.authentication, case .privateKey? = previous?.authentication {
            try? vault.removePrivateKey(for: connection.id)
        }
        try await manager.update(connection)
        if password != nil || passphrase != nil || privateKeyPEM != nil || previous?.authentication != connection.authentication {
            // Credentials live in the Keychain, outside the connection
            // record; this tells the extension to rebuild its sessions.
            SyncSharedState.bumpCredentialRevision(serverID: connection.id)
        }
        // refresh() moves the server between Finder locations if
        // `finderPresentation` changed and makes the extension reload
        // (nickname, root path, credentials).
        await refresh()
        await domains.signalServerRefresh(for: connection.id)
    }

    private func storeSecrets(for connection: ServerConnection, password: String?, passphrase: String?, privateKeyPEM: String?) throws {
        switch connection.authentication {
        case .password:
            if let password { try vault.setPassword(password, for: connection.id) }
        case .privateKey:
            if let privateKeyPEM { try vault.setPrivateKey(pem: privateKeyPEM, for: connection.id) }
            if let passphrase { try vault.setPassphrase(passphrase, for: connection.id) }
        }
    }

    /// Key-based connections saved before keys were kept in the Keychain
    /// can't sign in from Finder until the key is chosen again.
    func needsKeyReimport(_ connection: ServerConnection) -> Bool {
        guard case .privateKey = connection.authentication else { return false }
        return ((try? vault.privateKeyMaterial(for: connection.id)) ?? nil) == nil
    }

    func remove(id: UUID) async throws {
        try await manager.remove(id: id)
        // Clear any per-plugin cached state + protected-path registry entries
        // so stale detection blobs don't linger after the connection is gone.
        PluginStateStore().clearAll(connectionID: id)
        ProtectedPathRegistry().clear(connectionID: id)
        syncFailureStore.clearAll(connectionID: id)
        try? vault.removeAll(for: id)
        // The extension drops the server's items when it reloads its
        // settings; refresh() also removes an own-location domain.
        await domains.evictRemovedServer(connectionID: id)
        await refresh()
    }

    func revealInFinder(_ connection: ServerConnection) async {
        do {
            // Until Finder has created the server's folder, show the Moor
            // folder it will appear in.
            var target = try await domains.userVisibleURL(for: connection.id)
            if target == nil { target = try await domains.moorRootURL() }
            guard let url = target else {
                MoorLog.app.error("No user-visible URL for \(connection.id, privacy: .public)")
                return
            }
            // activateFileViewerSelecting brings Finder to the front AND
            // selects the target — the documented Reveal-in-Finder behaviour.
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            MoorLog.app.error("Reveal failed: \(String(describing: error), privacy: .public)")
        }
    }

    func refreshFinder(_ connection: ServerConnection) async {
        await domains.signalServerRefresh(for: connection.id)
        // Re-read the FPE-written enumeration timestamp shortly after the
        // signal so the "Last synced" label flips to "just now" without
        // waiting for the next 30s tick.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        freshnessTick &+= 1
    }

    /// The newer of two signals: the extension's observed sync health
    /// (published continuously while Finder uses the server) and the app's
    /// own last Test Connection.
    func status(for connection: ServerConnection) -> ConnectionStatus {
        let _ = freshnessTick
        let own = statuses[connection.id]
        if case .connecting = own { return .connecting }
        guard let sync = SyncSharedState.status(for: connection.id), sync.health != .unknown else {
            return own ?? .disconnected
        }
        if let ownAt = lastStatusCheckAt[connection.id], let own, ownAt > sync.updatedAt {
            return own
        }
        switch sync.health {
        case .connected:
            return .connected(since: sync.lastContact ?? sync.updatedAt)
        case .offline:
            return .failed(message: sync.message ?? "The server can't be reached.")
        case .signInProblem:
            return .failed(message: sync.message ?? "The server rejected Moor's sign-in.")
        case .unknown:
            return own ?? .disconnected
        }
    }

    /// The extension's sync status for a server, if it has published one.
    func syncStatus(for connectionID: UUID) -> ServerSyncStatus? {
        let _ = freshnessTick
        return SyncSharedState.status(for: connectionID)
    }

    // MARK: - Sync failures + last-synced surface

    /// All recorded sync failures for a connection, oldest first. Reads
    /// straight from the App Group store so the FPE's writes show up
    /// without an in-memory cache to invalidate.
    func syncFailures(for connectionID: UUID) -> [SyncFailure] {
        syncFailureStore.failures(connectionID: connectionID)
    }

    func dismissSyncFailure(_ failureID: UUID, on connectionID: UUID) {
        syncFailureStore.clear(failureID: failureID, connectionID: connectionID)
        syncFailureVersion &+= 1
    }

    func clearAllSyncFailures(for connectionID: UUID) {
        syncFailureStore.clearAll(connectionID: connectionID)
        syncFailureVersion &+= 1
    }

    /// Called from `MoorApp.handleIncomingURL` when the FPE deep-links a
    /// fresh failure. Bumps the published version so listening views
    /// re-render.
    func bumpSyncFailureVersion() {
        syncFailureVersion &+= 1
    }

    /// Posts a Notification Center entry for an FPE-reported upload
    /// failure. The FPE itself can't reliably post UN notifications (no
    /// authorization context) — routing through the main app is simpler.
    func notifyUploadFailed(_ failure: SyncFailure) async {
        await notifications.post(.uploadFailed(filename: failure.filename, reason: failure.reason))
    }

    /// Sync issue IDs already seen; nil until the first pass, which only
    /// records what's there so a relaunch doesn't re-announce old issues.
    private var seenSyncIssueIDs: Set<UUID>?

    /// The extension records issues straight into the App Group store; this
    /// posts a notification for each new one (at most three per pass).
    private func notifyNewSyncIssues() {
        var current: [SyncFailure] = []
        for connection in connections {
            current += syncFailureStore.failures(connectionID: connection.id)
        }
        let ids = Set(current.map(\.id))
        defer { seenSyncIssueIDs = ids }
        guard let seen = seenSyncIssueIDs else { return }
        let fresh = current.filter { !seen.contains($0.id) }.sorted { $0.at < $1.at }
        for failure in fresh.suffix(3) {
            Task { await notifyUploadFailed(failure) }
        }
    }

    /// Last successful Finder enumeration for a connection. Written by the
    /// FPE on every successful directory listing; nil for brand-new
    /// connections that have never been opened in Finder.
    func lastEnumerated(for connectionID: UUID) -> Date? {
        // Re-read freshness tick as a hint to the SwiftUI dependency tracker
        // so views observing this method recompute when the ticker fires.
        let _ = freshnessTick
        return SyncSharedState.status(for: connectionID)?.lastContact
    }

    /// Single mutation point for connection status so the in-memory view-model
    /// state, the App Group shared `ConnectionStatusStore`, and the File
    /// Provider enumerator all stay in sync. Writing to the store lets the
    /// FPE pick the right badge glyph (checkmark / syncing / warning) when
    /// it builds the server-root item; signaling moor-root re-enumeration
    /// makes Finder re-read that item immediately.
    private func setStatus(_ status: ConnectionStatus, for connectionID: UUID) {
        statuses[connectionID] = status
        if case .connecting = status { return }
        lastStatusCheckAt[connectionID] = Date()
    }

    /// Attempts a test connection and tracks status transitions so the UI can
    /// pulse dots / surface notifications. Returns the fingerprint on success
    /// or a human-readable error message on failure.
    enum TestOutcome: Equatable {
        case success(fingerprint: String)
        case failure(message: String)
        case hostKeyMismatch(expected: KnownHost, actual: String)
    }

    let knownHosts = KnownHostStore()

    /// Forgets the stored fingerprint for a connection. The next Test
    /// Connection will TOFU-accept and persist whatever the server presents.
    func acceptNewHostKey(for connection: ServerConnection) async -> TestOutcome {
        try? knownHosts.forget(connectionID: connection.id)
        let outcome = await testAndTrackConnection(connection)
        // Finder's sessions for this server are sitting out a host-key
        // cooldown; a new revision makes the extension rebuild them now.
        SyncSharedState.bumpCredentialRevision(serverID: connection.id)
        await domains.signalServerRefresh(for: connection.id)
        return outcome
    }

    @discardableResult
    func testAndTrackConnection(_ connection: ServerConnection, silent: Bool = false) async -> TestOutcome {
        setStatus(.connecting, for: connection.id)
        do {
            let credentials = try vault.resolve(for: connection)
            let result = try await RemoteFileClientFactory.testConnection(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            setStatus(.connected(since: Date()), for: connection.id)
            // Background refreshes shouldn't spam the user with OS-level
            // "Connected to X" banners; only user-initiated tests notify.
            if !silent {
                await notifications.post(.connectionEstablished(nickname: connection.nickname))
                // User-initiated test implies the user is interested in
                // this server; run plugin detection as a follow-up so the
                // detail view gets badge + Quick Access without a second
                // explicit action. Fire-and-forget — detection failure
                // doesn't regress the test-success result.
                Task { @MainActor [weak self] in
                    await self?.detectServerTypes(for: connection)
                }
            }
            let fingerprint = result.fingerprint?.display ?? "Connected"
            return .success(fingerprint: fingerprint)
        } catch let mismatch as HostKeyMismatchError {
            setStatus(.failed(message: "Server identity changed"), for: connection.id)
            return .hostKeyMismatch(expected: mismatch.expected, actual: mismatch.actual.display)
        } catch {
            let message = HumanErrorFormatter.describe(error)
            setStatus(.failed(message: message), for: connection.id)
            return .failure(message: message)
        }
    }

    /// Connects to the server once, runs every enabled `ServerTypeDetector`,
    /// then disconnects. Intended to run after a user-initiated Test
    /// Connection succeeds; detectors persist their own state into
    /// `PluginStateStore`, so all this method does at the end is bump
    /// `detectionVersion` to trigger badge/section re-render.
    func detectServerTypes(for connection: ServerConnection) async {
        let detectors = MoorPluginRegistry.shared.serverTypeDetectors()
        guard !detectors.isEmpty else { return }
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            let rootPath = connection.defaultRemotePath.map { $0.isEmpty ? "/" : $0 } ?? "/"
            for detector in detectors {
                do {
                    _ = try await detector.detect(connection: connection, client: client, rootPath: rootPath)
                } catch {
                    MoorLog.plugin.error(
                        "detector \(detector.id, privacy: .public) failed: \(String(describing: error), privacy: .public)"
                    )
                }
            }
            await client.disconnect()
            detectionVersion &+= 1
        } catch {
            MoorLog.plugin.error(
                "detectServerTypes failed for \(connection.id, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
    }

    /// Entry point for drop-on-detail-view. Iterates enabled
    /// `ConnectionDropHandler`s in registration order; the first one that
    /// claims the files gets to resolve them into a `ConnectionDropAction`.
    ///
    /// Files are copied into Moor's sandbox first so that downstream reads
    /// (archive open, entry extract, install pipeline) never touch the
    /// user-provided URL again. Without this, a `.mrpack` located inside
    /// another app's container (e.g. a launcher's Containers directory)
    /// triggers macOS's "access data from other apps" consent prompt on
    /// every read.
    /// Constructs the right sheet-facing model for a resolved drop
    /// action and stores it on the VM keyed by connection ID. The
    /// `.sheet(item: $list.pendingDropAction)` closure in MoorApp
    /// looks up the model from this dict rather than building it
    /// inline — critical for preventing SwiftUI re-renders from
    /// silently discarding an in-flight upload/install task.
    private func prepareModel(for action: ConnectionDropAction, connection: ServerConnection) {
        switch action.kind {
        case .installModpack(let fileURL, let connectionID):
            // Cancel any pre-existing install for this connection — two rapid
            // drops can otherwise orphan the first model's task (still running,
            // no VM reference, eventually writes to a server the user already
            // walked away from).
            activeModpackInstalls[connectionID]?.cancelActive()
            let model = ModpackInstallModel(
                connection: connection,
                mrpackURL: fileURL,
                vault: vault,
                knownHosts: knownHosts,
                domains: domains,
                advisoryRequester: { [weak self] request, onProceed in
                    self?.requestAdvisory(request, onProceed: onProceed)
                }
            )
            activeModpackInstalls[connectionID] = model
            model.start()
        case .uploadJars(let sourceURLs, let target, let connectionID):
            activeJarUploads[connectionID]?.cancelActive()
            let model = JarUploadModel(
                connection: connection,
                sourceURLs: sourceURLs,
                target: target,
                vault: vault,
                knownHosts: knownHosts,
                domains: domains,
                advisoryRequester: { [weak self] request, onProceed in
                    self?.requestAdvisory(request, onProceed: onProceed)
                }
            )
            activeJarUploads[connectionID] = model
            model.start()
        }
    }

    /// Tears down the sheet-facing model when the drop sheet dismisses.
    /// Cancels any in-flight task + drops the reference so the model
    /// deallocates cleanly.
    func clearDropModel(for action: ConnectionDropAction) {
        switch action.kind {
        case .installModpack(_, let connectionID):
            activeModpackInstalls[connectionID]?.cancelActive()
            activeModpackInstalls[connectionID] = nil
        case .uploadJars(_, _, let connectionID):
            activeJarUploads[connectionID]?.cancelActive()
            activeJarUploads[connectionID] = nil
        }
    }

    func handleDrop(_ fileURLs: [URL], onto connection: ServerConnection) {
        guard !fileURLs.isEmpty else { return }
        Task { [weak self] in
            // Copying can take a while for big drops; keep it off the main actor.
            let sandboxed = await Task.detached { Self.copyIntoSandbox(fileURLs) }.value
            do {
                guard let self else { return }
                guard !sandboxed.isEmpty else {
                    MoorLog.plugin.error("Drop file copy failed; nothing to hand to plugins")
                    return
                }
                for handler in MoorPluginRegistry.shared.connectionDropHandlers() {
                    guard handler.canHandle(fileURLs: sandboxed) else { continue }
                    if let action = handler.resolve(fileURLs: sandboxed, connection: connection) {
                        // Pre-build the sheet's model + store it on the VM
                        // so the `.sheet(item:)` closure in MoorApp can
                        // look it up by connectionID. Inline construction
                        // would let SwiftUI re-render the closure and
                        // silently swap in a blank model mid-upload.
                        self.prepareModel(for: action, connection: connection)
                        self.pendingDropAction = action
                        return
                    }
                }
                MoorLog.plugin.info("No plugin claimed drop of \(sandboxed.count, privacy: .public) file(s)")
                Self.cleanupSandboxCopies(sandboxed)
            }
        }
    }

    /// Copies each source URL into a fresh per-drop subdirectory under
    /// `FileManager.temporaryDirectory`. Wraps access in
    /// `startAccessingSecurityScopedResource` to honor the security scope
    /// macOS hands us via drag-drop / file pickers. Returns only the URLs it
    /// successfully copied.
    nonisolated static func copyIntoSandbox(_ sources: [URL]) -> [URL] {
        var copies: [URL] = []
        for source in sources {
            let accessing = source.startAccessingSecurityScopedResource()
            defer { if accessing { source.stopAccessingSecurityScopedResource() } }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("moor-drop-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent(source.lastPathComponent)
                try FileManager.default.copyItem(at: source, to: dest)
                copies.append(dest)
            } catch {
                MoorLog.app.error(
                    "Drop file copy failed for \(source.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                )
                try? FileManager.default.removeItem(at: dir)
            }
        }
        return copies
    }

    /// Deletes the `moor-drop-<uuid>/` parent of each URL. Safe to call more
    /// than once; a missing path is not an error.
    nonisolated static func cleanupSandboxCopies(_ urls: [URL]) {
        for url in urls {
            let parent = url.deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix("moor-drop-") {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }

    /// Entry point for the `moor://delete-request` URL scheme: the File
    /// Provider extension refused a delete on a protected path and asked the
    /// main app to confirm. Resolves the matching `ProtectedPath` to pick up
    /// the reason + typed-confirmation flag, then surfaces
    /// `pendingDeleteRequest` so the sheet binds to it.

    func presentDeleteConfirmation(connectionID: UUID, path: String) {
        let all = ProtectedPathRegistry().protectedPaths(connectionID: connectionID)
        guard let match = ProtectedPathMatcher.match(deletePath: path, against: all) else {
            // Refuse unmatched paths. The legitimate trigger for this URL
            // scheme is the File Provider extension reporting a rejected
            // delete on a registered protected path — if the path isn't in
            // the registry, the request came from somewhere else (a
            // browser opening a crafted `moor://` URL, a stale deep link,
            // etc.), and we shouldn't offer to delete on the user's
            // behalf. The typed-confirmation gate downstream is a
            // backstop, not the primary check.
            MoorLog.app.error(
                "Refusing delete-request for unregistered path \(path, privacy: .public) on connection \(connectionID.uuidString, privacy: .public)"
            )
            return
        }
        pendingDeleteRequest = DeleteRemoteFolderRequest(
            connectionID: connectionID,
            path: path,
            humanName: match.humanName,
            reason: match.reason,
            requiresTypedConfirmation: match.requiresTypedConfirmation
        )
    }

    /// Kicks off a background scan. Listing + hashing happens without any
    /// sheet on screen — the user sees a small inline progress indicator
    /// in the connection detail view. Once the scan reaches `.results`,
    /// auto-surfaces the full sheet for review. If a scan already exists
    /// for this connection, re-uses it: if it's already at `.results` we
    /// open the sheet, otherwise let the in-flight scan finish.
    func startScanMods(for connection: ServerConnection) {
        startScanMods(for: connection, targetFiles: nil)
    }

    /// Entry point for the "Review Updates" flow off the detail-view
    /// banner. Scopes the scan to just the jars the background checker
    /// flagged, so reviewing 1 outdated mod out of 200 doesn't re-hash
    /// the 199 that are fine. Reuses the same sheet + apply pipeline.
    func startReviewUpdates(
        for connection: ServerConnection,
        snapshot: ModUpdateSnapshot
    ) {
        // If a full Scan Mods is already in flight, leave it alone —
        // reviewing it gets the user more context than a narrow list.
        if activeScans[connection.id] != nil {
            startScanMods(for: connection)
            return
        }
        startScanMods(for: connection, targetFiles: snapshot.updatedFiles)
    }

    private func startScanMods(
        for connection: ServerConnection,
        targetFiles: [String]?
    ) {
        if let existing = activeScans[connection.id] {
            if case .results = existing.phase {
                pendingScanMods = ScanModsRequest(connectionID: connection.id)
            }
            return
        }
        let model = ScanModsModel(
            connection: connection,
            vault: vault,
            knownHosts: knownHosts,
            domains: domains,
            scanCache: scanCache(for: connection.id),
            targetFiles: targetFiles,
            advisoryRequester: { [weak self] request, onProceed in
                self?.requestAdvisory(request, onProceed: onProceed)
            },
            onSuccessfulUpdates: { [weak self] paths in
                self?.pruneUpdateSnapshot(
                    successfulPaths: paths,
                    connectionID: connection.id
                )
            }
        )
        activeScans[connection.id] = model
        // Watch `phase`: when the scan reaches `.results`, surface the
        // sheet. When it reaches a terminal state (`.done` / `.failed` /
        // `.listFailed`), tear the subscription down and drop the model.
        // The `.applying` phase stays in the model — user started it
        // from an open sheet.
        scanPhaseSubscriptions[connection.id] = model.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self, weak model] phase in
                guard let self, let model else { return }
                self.handleScanPhaseChange(phase, connectionID: connection.id, model: model)
            }
        model.start()
    }

    /// Called by the sheet when the user explicitly cancels or closes a
    /// finished scan. Clears both the model and the sheet binding.
    func cancelScanMods(for connectionID: UUID) {
        activeScans[connectionID]?.cancelActive()
        activeScans[connectionID] = nil
        scanPhaseSubscriptions[connectionID] = nil
        if pendingScanMods?.connectionID == connectionID {
            pendingScanMods = nil
        }
    }

    private func handleScanPhaseChange(
        _ phase: ScanModsModel.Phase,
        connectionID: UUID,
        model: ScanModsModel
    ) {
        switch phase {
        case .results:
            // First transition into `.results` — raise the sheet so the
            // user can review. Idempotent: setting pendingScanMods to the
            // same connection ID again is harmless (same Identifiable id).
            if pendingScanMods?.connectionID != connectionID {
                pendingScanMods = ScanModsRequest(connectionID: connectionID)
            }
        case .done, .failed, .listFailed:
            // The sheet (if still open) will display the terminal state.
            // Detach the phase observer; the model stays alive as long
            // as the sheet is showing so the user can read the summary.
            scanPhaseSubscriptions[connectionID] = nil
        default:
            break
        }
    }

    // MARK: - Scan plugins (M7)

    /// Mirror of `startScanMods(for:)` for the `plugins/` folder. Kicks
    /// off a background list + build-rows pass; sheet auto-raises when
    /// phase reaches `.results`. Users can run scan-mods and scan-plugins
    /// concurrently on the same connection.
    func startScanPlugins(for connection: ServerConnection) {
        if let existing = activePluginScans[connection.id] {
            if case .results = existing.phase {
                pendingScanPlugins = ScanPluginsRequest(connectionID: connection.id)
            }
            return
        }
        let model = ScanPluginsModel(
            connection: connection,
            vault: vault,
            knownHosts: knownHosts,
            domains: domains,
            advisoryRequester: { [weak self] request, onProceed in
                self?.requestAdvisory(request, onProceed: onProceed)
            }
        )
        activePluginScans[connection.id] = model
        pluginScanPhaseSubscriptions[connection.id] = model.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self, weak model] phase in
                guard let self, let model else { return }
                self.handlePluginScanPhaseChange(phase, connectionID: connection.id, model: model)
            }
        model.start()
    }

    func cancelScanPlugins(for connectionID: UUID) {
        activePluginScans[connectionID]?.cancelActive()
        activePluginScans[connectionID] = nil
        pluginScanPhaseSubscriptions[connectionID] = nil
        if pendingScanPlugins?.connectionID == connectionID {
            pendingScanPlugins = nil
        }
    }

    private func handlePluginScanPhaseChange(
        _ phase: ScanPluginsModel.Phase,
        connectionID: UUID,
        model: ScanPluginsModel
    ) {
        switch phase {
        case .results:
            if pendingScanPlugins?.connectionID != connectionID {
                pendingScanPlugins = ScanPluginsRequest(connectionID: connectionID)
            }
        case .done, .failed, .listFailed:
            pluginScanPhaseSubscriptions[connectionID] = nil
        default:
            break
        }
    }

    // MARK: - Config Explorer (M8)

    /// Opens the Server Configs sheet. Model persists across sheet
    /// dismissal so unsaved edits survive if the user closes + reopens.
    /// Dropped on the floor only when the user hits Close.
    func startConfigEditor(for connection: ServerConnection) {
        if activeConfigEditors[connection.id] == nil {
            let model = ConfigExplorerModel(
                connection: connection,
                vault: vault,
                knownHosts: knownHosts,
                domains: domains,
                advisoryRequester: { [weak self] request, onProceed in
                    self?.requestAdvisory(request, onProceed: onProceed)
                }
            )
            activeConfigEditors[connection.id] = model
            model.start()
        }
        pendingConfigEditor = ConfigEditorRequest(connectionID: connection.id)
    }

    // MARK: - Server Logs (M9)

    /// Opens the logs viewer. Model persists across sheet dismissal so
    /// the user's search text + level filter survive an accidental
    /// close.
    func startLogsViewer(for connection: ServerConnection) {
        if activeLogs[connection.id] == nil {
            let model = LogsViewerModel(
                connection: connection,
                vault: vault,
                knownHosts: knownHosts
            )
            activeLogs[connection.id] = model
        }
        pendingLogs = LogsRequest(connectionID: connection.id)
    }

    func cancelLogsViewer(for connectionID: UUID) {
        activeLogs[connectionID]?.cancelActive()
        activeLogs[connectionID] = nil
        if pendingLogs?.connectionID == connectionID {
            pendingLogs = nil
        }
    }

    // MARK: - World Export

    /// Opens the Export World sheet. Model persists across sheet
    /// dismissal so a long-running download/upload survives an
    /// accidental close — the user can re-open via the same button and
    /// see progress still ticking.
    func startWorldExport(for connection: ServerConnection) {
        guard let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        ) else { return }
        if activeWorldExports[connection.id] == nil {
            let model = WorldExportModel(
                connection: connection,
                detection: detection,
                vault: vault,
                knownHosts: knownHosts
            )
            activeWorldExports[connection.id] = model
        }
        pendingWorldExport = WorldExportRequest(connectionID: connection.id)
    }

    func cancelWorldExport(for connectionID: UUID) {
        activeWorldExports[connectionID]?.cancelActive()
        activeWorldExports[connectionID] = nil
        if pendingWorldExport?.connectionID == connectionID {
            pendingWorldExport = nil
        }
    }

    func cancelConfigEditor(for connectionID: UUID) {
        activeConfigEditors[connectionID]?.cancelActive()
        activeConfigEditors[connectionID] = nil
        if pendingConfigEditor?.connectionID == connectionID {
            pendingConfigEditor = nil
        }
    }

    /// Central entry point for any flow that wants to show the
    /// restart-advisory. If the user has already suppressed this
    /// `(connection, operation)` pair for the session, `onProceed` is
    /// invoked immediately without a sheet. Otherwise the sheet is
    /// presented; on Continue the VM calls `onProceed`, honoring the
    /// "don't remind me" checkbox by recording the suppression first.
    func requestAdvisory(
        _ request: RestartAdvisory.Request,
        onProceed: @escaping @MainActor () -> Void
    ) {
        if advisoryStore.shouldSuppress(
            connectionID: request.connectionID,
            operation: request.operation
        ) {
            onProceed()
            return
        }
        pendingAdvisory = AdvisoryRequest(request: request, onProceed: onProceed)
    }

    /// Called by the sheet when the user hits Continue. `suppressFuture`
    /// is the state of the "don't remind me this session" checkbox.
    func acceptAdvisory(
        _ advisory: AdvisoryRequest,
        suppressFuture: Bool
    ) {
        if suppressFuture {
            advisoryStore.markSuppressed(
                connectionID: advisory.request.connectionID,
                operation: advisory.request.operation
            )
        }
        pendingAdvisory = nil
        advisory.onProceed()
    }

    /// Cancel path — advisory is dismissed, no work runs.
    func cancelAdvisory() {
        pendingAdvisory = nil
    }

    func startManualMCFolder(for connection: ServerConnection) {
        pendingManualMCFolder = ManualMCFolderRequest(connectionID: connection.id)
    }

    /// Called after the manual-folder sheet saves. Bumps detection version
    /// so every view reading from PluginStateStore re-queries immediately.
    func didSetManualMCFolder() {
        detectionVersion &+= 1
    }

    /// Full-reset Finder state: unregisters and re-registers the Moor domain so
    /// any stale server folders Finder is caching get wiped. Use when Finder
    /// shows ghosts of deleted connections or when the app icon isn't picked
    /// up after a rebuild.
    func resetFinderRegistration() async {
        do {
            try await domains.resetMoorRegistration()
        } catch {
            MoorLog.app.error("Reset Finder failed: \(String(describing: error), privacy: .public)")
        }
        // The reset re-adds only the umbrella domain; bring back servers
        // that have their own Finder location.
        await syncDomains()
    }

    // MARK: - Domain bootstrap

    private var didBootstrap = false

    /// One-time at first refresh: remove stale per-connection domains left
    /// over from the pre-umbrella-domain architecture, then ensure the
    /// "Moor" umbrella domain is registered.
    private func bootstrapDomainsOnce() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        // Detect bundle-id renames (e.g. `co.later.Moor` → `io.moor.Moor`)
        // and force fileproviderd to re-read the extension's Info.plist
        // by removing + re-adding the domain. No-op when the bundle id
        // hasn't changed. Runs before legacy cleanup so the new
        // registration is in place when downstream signalling hits.
        await domains.migrateIfNeeded()
        await domains.removeLegacyDomains()
        do {
            try await domains.ensureMoorDomainRegistered()
            MoorLog.app.info("Moor umbrella domain registered")
            await domains.signalMoorRootRefresh()
        } catch {
            MoorLog.app.error("Failed to register Moor domain: \(String(describing: error), privacy: .public)")
        }
    }
}
