import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Audits the mods/ folder of a Minecraft-detected server: lists every jar,
/// stream-hashes each via `RemoteFileClient.readChunks(...)` without
/// writing to disk, classifies via `ClientModDetector.classifyByHash(...)`
/// (bundled DB + Modrinth API), and lets the user remove the flagged ones
/// (with a backup zip saved to `~/Downloads` first, or a server-side
/// rename into `<root>/backups/`).
@MainActor
final class ScanModsModel: ObservableObject {
    enum Phase {
        case listing
        case listFailed(message: String)
        case scanning(done: Int, total: Int, currentFile: String?)
        case results
        case applying(step: ApplyStep, done: Int, total: Int)
        case done(summary: SummaryDisplay)
        case failed(message: String)
    }

    enum ApplyStep: String {
        case backingUp
        case removing
        case downloadingUpdates
        case uploadingUpdates
        case signalling
    }

    struct Row: Identifiable, Equatable {
        let id: UUID = UUID()
        let remotePath: String
        let filename: String
        let size: Int64
        /// SHA-1 of the jar bytes, computed during the scan. Optional
        /// because a read failure leaves the row in an `.unknown` state
        /// with no hash. Drives per-jar persistence (client-only
        /// override store) — renaming the file doesn't lose the
        /// override because the key is the bytes, not the name.
        let sha1: String?
        let classification: ClientModClassification
        /// M5: MC + loader compatibility verdict, computed against the
        /// cached `MinecraftDetection` when the jar's Modrinth lookup
        /// returned game_versions/loaders. `nil` when the mod isn't on
        /// Modrinth (DB hit only) or the server version isn't known.
        let versionConflict: VersionConflict?
        /// Populated when Modrinth has a newer version of this project
        /// that's compatible with the server's MC + loader. `nil` = no
        /// Modrinth identity, no newer compatible version, or update
        /// check failed.
        let latestVersion: LatestVersionInfo?
        /// Remove-from-server toggle. Mutually exclusive with
        /// `shouldUpdate` (toggling one clears the other).
        var shouldRemove: Bool
        /// Update-to-latest-version toggle. Only meaningful when
        /// `latestVersion != nil`.
        var shouldUpdate: Bool = false
        /// True when the user marked this SHA-1 as acceptable-on-this-
        /// server despite the classifier flagging it as client-only.
        /// Renders the row with a green "Server-safe (override)" badge;
        /// the user can tap the badge to revert back to "Client-only".
        var isClientOnlyOverridden: Bool = false
        /// Captured at scan time: was this row auto-checked by default
        /// (flagged client-only with high confidence, OR had an update
        /// available)? Drives the "relevant to the action" sort — these
        /// rows bubble to the top of the list and stay there regardless
        /// of the user's subsequent toggles. Separate from `shouldRemove`
        /// / `shouldUpdate` so the row position is stable across clicks.
        let autoCheckedAtScan: Bool
    }

    struct LatestVersionInfo: Equatable, Hashable {
        /// Short display like `"0.5.9"`. Falls back to the version ID
        /// when the version name isn't set by the mod author.
        let versionName: String
        /// Modrinth version ID (e.g. `"AANobbMI"`). Stable across
        /// renames.
        let versionID: String
        /// Filename Modrinth assigns to this version's primary file.
        /// Typically includes the new version number (e.g. `"sodium-fabric-0.5.9.jar"`).
        let filename: String
        /// Direct download URL for the jar from Modrinth's CDN.
        let downloadURL: URL
        /// SHA-512 of the upstream file — used to verify the download
        /// before it replaces the installed jar.
        let sha512: String
    }

    struct SummaryDisplay: Equatable {
        let removed: Int
        let updated: Int
        let skipped: Int
        let failures: [FailureRow]
        /// Set when the user chose the local-zip backup option.
        let backupArchiveURL: URL?
        /// Set when the user chose the server-side backup option; the
        /// remote directory where the jars now live.
        let serverBackupPath: String?

        struct FailureRow: Equatable, Identifiable {
            let id: UUID = UUID()
            let path: String
            let reason: String
        }
    }

    // MARK: - Published state

    @Published var phase: Phase = .listing
    @Published var rows: [Row] = []
    /// When true, removal backs up jars into `<root>/backups/moor-scan-<ts>/`
    /// on the server (zero local download). When false, falls back to the
    /// download-to-local-zip flow. Default: on.
    @Published var serverSideBackup: Bool = true

    // MARK: - Inputs

    let connection: ServerConnection

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let detector: ClientModDetector
    private let modBackup: ModBackup
    /// Injected at construction time by the owning VM. Called on
    /// Apply to give the VM a chance to present the restart-advisory
    /// sheet; when the user continues, the VM invokes the closure we
    /// handed it, which kicks off `applyChanges()`. When the advisory
    /// is suppressed for the session, the VM calls through immediately.
    private let advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)?
    /// Called after `applyChanges()` completes with the remote paths
    /// of jars that were successfully updated. The VM uses this to
    /// prune those paths from the saved `ModUpdateSnapshot` so the
    /// detail-view banner + sidebar badge clear without waiting for
    /// the next daily background check.
    private let onSuccessfulUpdates: (@MainActor (_ paths: [String]) -> Void)?
    /// Per-connection classification cache. Shared with the background
    /// `ModUpdateChecker` so re-scans don't re-stream jars or re-hit
    /// Modrinth when nothing's changed. `nil` in tests + test-only
    /// callers.
    private let scanCache: ScanResultCache?
    /// Per-connection store of user overrides for the classifier. When
    /// a row's SHA-1 is in the override set, the UI renders it as
    /// "server-safe (override)" even if the classifier flagged it.
    /// Kept here rather than on the view so the override applies to
    /// sort order + default selection, not just the badge colour.
    private let overrideStore: ClientOnlyOverrideStore
    /// When non-nil, scope the scan to just these remote paths instead
    /// of listing the entire mods/ folder. Drives the "Review updates"
    /// flow off the detail-view banner — the background checker already
    /// named which jars need updates, so there's no point re-listing
    /// 200 mods just to display 1 row.
    private let targetFiles: [String]?
    private var activeTask: Task<Void, Never>?
    private var tempRootURL: URL?

    /// True when the scan is scoped to `targetFiles` rather than the
    /// full mods/ folder. Drives sheet-header copy + the "Nothing to
    /// remove, just updates available" framing.
    var isUpdatesOnlyFlow: Bool { targetFiles != nil }

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        detector: ClientModDetector = ClientModDetector(),
        modBackup: ModBackup = ModBackup(),
        scanCache: ScanResultCache? = nil,
        overrideStore: ClientOnlyOverrideStore = ClientOnlyOverrideStore(),
        targetFiles: [String]? = nil,
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil,
        onSuccessfulUpdates: (@MainActor (_ paths: [String]) -> Void)? = nil
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.detector = detector
        self.modBackup = modBackup
        self.scanCache = scanCache
        self.overrideStore = overrideStore
        self.targetFiles = targetFiles
        self.advisoryRequester = advisoryRequester
        self.onSuccessfulUpdates = onSuccessfulUpdates
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.scan()
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
        cleanupTempRoot()
    }

    // MARK: - Row selection

    func toggleRemove(rowID: UUID) {
        guard let idx = rows.firstIndex(where: { $0.id == rowID }) else { return }
        if rows[idx].shouldRemove {
            rows[idx].shouldRemove = false
        } else {
            // Mutually exclusive with Update — removing something means
            // you aren't also keeping it.
            rows[idx].shouldRemove = true
            rows[idx].shouldUpdate = false
        }
    }

    func toggleUpdate(rowID: UUID) {
        guard let idx = rows.firstIndex(where: { $0.id == rowID }) else { return }
        guard rows[idx].latestVersion != nil else { return }
        if rows[idx].shouldUpdate {
            rows[idx].shouldUpdate = false
        } else {
            rows[idx].shouldUpdate = true
            rows[idx].shouldRemove = false
        }
    }

    /// Flips the client-only override for this row. When toggled on,
    /// the row renders as server-safe and the default-Remove behavior
    /// backs off for this SHA-1 on future scans of this connection.
    /// Toggled off restores the original classification.
    func toggleClientOnlyOverride(rowID: UUID) {
        guard let idx = rows.firstIndex(where: { $0.id == rowID }) else { return }
        guard let sha1 = rows[idx].sha1 else { return }
        let newValue = !rows[idx].isClientOnlyOverridden
        overrideStore.setOverridden(
            newValue,
            sha1: sha1,
            connectionID: connection.id
        )
        rows[idx].isClientOnlyOverridden = newValue
        // If the user just accepted the flag, they almost certainly
        // don't want Remove auto-checked anymore. Uncheck to make the
        // intent match what the row now shows.
        if newValue { rows[idx].shouldRemove = false }
    }

    func selectAllFlagged() {
        for idx in rows.indices {
            rows[idx].shouldRemove = (rows[idx].classification.side == .clientOnly)
            if rows[idx].shouldRemove { rows[idx].shouldUpdate = false }
        }
    }

    func selectConfirmedOnly() {
        for idx in rows.indices {
            let cls = rows[idx].classification
            rows[idx].shouldRemove = (cls.side == .clientOnly && cls.isHighConfidence)
            if rows[idx].shouldRemove { rows[idx].shouldUpdate = false }
        }
    }

    func selectAllUpdates() {
        for idx in rows.indices {
            let hasUpdate = rows[idx].latestVersion != nil
            rows[idx].shouldUpdate = hasUpdate
            if hasUpdate { rows[idx].shouldRemove = false }
        }
    }

    func deselectAll() {
        for idx in rows.indices {
            rows[idx].shouldRemove = false
            rows[idx].shouldUpdate = false
        }
    }

    // MARK: - Commit

    func commitRemoval() {
        let removeCount = rows.filter(\.shouldRemove).count
        let updateCount = rows.filter(\.shouldUpdate).count
        guard removeCount + updateCount > 0 else { return }
        guard let advisoryRequester else {
            // Tests or standalone callers — no VM, proceed without advisory.
            kickOffApply()
            return
        }
        let request = buildAdvisoryRequest(removeCount: removeCount, updateCount: updateCount)
        advisoryRequester(request) { [weak self] in
            self?.kickOffApply()
        }
    }

    private func kickOffApply() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.applyChanges()
        }
    }

    /// Builds the change-summary + body text the advisory sheet will
    /// render. Operation kind leans on whichever action is more active
    /// — updates re-download bytes, so they win the "more destructive"
    /// coin flip when both are present.
    private func buildAdvisoryRequest(removeCount: Int, updateCount: Int) -> RestartAdvisory.Request {
        var summary: [String] = []
        if removeCount > 0 {
            summary.append("Remove \(removeCount) jar\(removeCount == 1 ? "" : "s") from mods/")
        }
        if updateCount > 0 {
            summary.append("Update \(updateCount) jar\(updateCount == 1 ? "" : "s") to newer Modrinth versions")
        }
        let operation: RestartAdvisory.OperationKind =
            updateCount > 0 ? .modUpdate : .modRemoval
        return RestartAdvisory.Request(
            connectionID: connection.id,
            operation: operation,
            title: "Stop the server before continuing",
            changeSummary: summary,
            bodyText: "Changes to the mods folder while the server is running can corrupt saves or cause crashes. Stop the server in your host panel first, then continue here."
        )
    }

    // MARK: - Scan

    private func scan() async {
        phase = .listing
        let rootPath = resolvedMinecraftRootPath()
        let modsPath = Self.joining("mods", under: rootPath)

        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }

            // Either scope to just the files the caller named (Review
            // Updates flow), or list the whole mods/ folder (Scan Mods
            // flow). The former avoids a pointless listDirectory +
            // hash of 200 mods when we already know the 1 jar that
            // needs attention.
            let jars: [RemoteFile]
            if let targetFiles, !targetFiles.isEmpty {
                jars = await Self.resolveTargetFiles(
                    targetFiles,
                    modsPath: modsPath,
                    client: client
                )
                guard !jars.isEmpty else {
                    phase = .done(summary: SummaryDisplay(
                        removed: 0, updated: 0, skipped: 0, failures: [],
                        backupArchiveURL: nil, serverBackupPath: nil
                    ))
                    return
                }
            } else {
                let entries: [RemoteFile]
                do {
                    entries = try await client.listDirectory(at: modsPath)
                } catch {
                    phase = .listFailed(message: "Could not list \(modsPath): \(HumanErrorFormatter.describe(error))")
                    return
                }
                jars = entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".jar") }
                guard !jars.isEmpty else {
                    phase = .done(summary: SummaryDisplay(
                        removed: 0, updated: 0, skipped: 0, failures: [],
                        backupArchiveURL: nil, serverBackupPath: nil
                    ))
                    return
                }
            }

            // Streaming scan: each jar is read in 64 KB chunks over SFTP,
            // hashed as bytes flow in (no local disk writes, no persistent
            // file), then classified via DB SHA-1 + filename prefix +
            // Modrinth /version_file/{sha1}. Version-compat check runs
            // against the cached MinecraftDetection when Modrinth returns
            // game_versions/loaders. Concurrency of 4 means SFTP reads
            // serialize on the client actor (SFTP serializes anyway) but
            // Modrinth lookups run concurrently — the critical path becomes
            // network rather than serialized HTTP.
            phase = .scanning(done: 0, total: jars.count, currentFile: nil)
            let cachedDetection = PluginStateStore().read(
                MinecraftDetection.self,
                pluginID: MoorMinecraftPlugin.pluginID,
                connectionID: connection.id
            )
            // Serial reads: NIOSSH's SSH child-channel state machine
            // hits a precondition failure when multiple parallel file
            // opens race on the same SFTP session. Citadel 0.12.1
            // against macOS 26.3 crashes under concurrency even with
            // its own actor synchronization. One jar at a time over
            // SFTP is slower but crash-free — and the Modrinth lookup
            // dominates latency anyway, so the hit is smaller than it
            // looks on paper.
            var scannedRows: [Row] = []
            var completed = 0
            for remote in jars {
                if Task.isCancelled { break }
                let row = await scanOne(remote: remote, client: client, detection: cachedDetection)
                completed += 1
                if let row {
                    scannedRows.append(row)
                    phase = .scanning(
                        done: completed,
                        total: jars.count,
                        currentFile: row.filename
                    )
                } else {
                    phase = .scanning(
                        done: completed,
                        total: jars.count,
                        currentFile: nil
                    )
                }
            }
            // Auto-checked rows (flagged for removal OR updatable) bubble
            // to the top so the user's eye lands on them first; within
            // each group, rows are alphabetical by filename for stable
            // scanning down the list. Position is captured from the
            // scan-time snapshot so clicking toggles doesn't re-shuffle.
            scannedRows.sort { lhs, rhs in
                if lhs.autoCheckedAtScan != rhs.autoCheckedAtScan {
                    return lhs.autoCheckedAtScan
                }
                return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
            }
            rows = scannedRows
            phase = .results
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    /// Streams one jar's bytes, hashes them, classifies. No disk writes.
    /// Returns a `Row` even on classification-failure paths so the user
    /// sees every jar that's on the server, with "Unknown" rows for the
    /// cases where hashing or Modrinth didn't resolve.
    private func scanOne(
        remote: RemoteFile,
        client: any RemoteFileClient,
        detection: MinecraftDetection?
    ) async -> Row? {
        // Cache hit on (filename, size) lets us skip the entire SFTP
        // stream-hash + Modrinth lookup pipeline — the biggest time
        // cost in a scan. When we hit we still need a fresh version-
        // conflict computation (cheap, local) since the server's
        // detection may have updated since the cache entry was written.
        let cacheKey = ScanResultCache.Key(filename: remote.name, size: remote.size)
        if let cache = scanCache, let cached = await cache.get(cacheKey) {
            MoorLog.minecraft.debug(
                "Scan cache hit for \(remote.name, privacy: .public)"
            )
            let conflict = Self.computeVersionConflict(
                classification: cached.classification,
                serverDetection: detection
            )
            let latestVersion = cached.latestVersion.map(Self.convertLatest)
            let overridden = overrideStore.isOverridden(
                sha1: cached.sha1,
                connectionID: connection.id
            )
            // Auto-check rules — mutually exclusive per row:
            //   * Update wins when there's a newer compatible version;
            //     the user's primary action should be "keep it fresh",
            //     not "delete it", even for client-only flagged mods
            //     (they can still uncheck + check Remove to delete).
            //   * Otherwise Remove auto-checks for high-confidence
            //     client-only jars, but ONLY when the user hasn't
            //     explicitly overridden the client-only flag.
            let defaultUpdate = latestVersion != nil
            let defaultRemove = !defaultUpdate
                && !isUpdatesOnlyFlow
                && !overridden
                && cached.classification.side == .clientOnly
                && cached.classification.isHighConfidence
            let autoChecked = defaultRemove || defaultUpdate
            return Row(
                remotePath: remote.path,
                filename: remote.name,
                size: remote.size,
                sha1: cached.sha1,
                classification: cached.classification,
                versionConflict: conflict,
                latestVersion: latestVersion,
                shouldRemove: defaultRemove,
                shouldUpdate: defaultUpdate,
                isClientOnlyOverridden: overridden,
                autoCheckedAtScan: autoChecked
            )
        }

        let sha1: String?
        do {
            let chunks = client.readChunks(at: remote.path, chunkSize: 64 * 1024)
            sha1 = try await HashVerifier.sha1HexStreaming(chunks: chunks)
        } catch {
            MoorLog.minecraft.info(
                "Scan stream-hash failed for \(remote.name, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            sha1 = nil
        }
        let classification: ClientModClassification
        if let sha1 {
            classification = await detector.classifyByHash(
                sha1: sha1,
                filename: remote.name,
                allowNetwork: true
            )
        } else {
            classification = ClientModClassification(side: .unknown, source: .noSignal)
        }
        let conflict = Self.computeVersionConflict(
            classification: classification,
            serverDetection: detection
        )
        let latest = await Self.checkForUpdate(
            sha1: sha1,
            classification: classification,
            serverDetection: detection
        )
        // Persist to cache so the next scan of this server (interactive
        // or background) reuses these results. Classification is stable
        // across TTL; update info could shift, but TTL bounds staleness.
        if let cache = scanCache, let sha1 {
            await cache.set(cacheKey, ScanResultCache.CachedResult(
                sha1: sha1,
                classification: classification,
                latestVersion: latest.map(Self.convertToCache),
                cachedAt: Date()
            ))
        }
        // Same defaults as the cache-hit branch: Update wins when
        // available, otherwise Remove auto-checks for high-confidence
        // client-only jars — unless the user has explicitly overridden
        // this SHA-1 as acceptable-on-this-server.
        let overridden = sha1.map {
            overrideStore.isOverridden(sha1: $0, connectionID: connection.id)
        } ?? false
        let defaultUpdate = latest != nil
        let defaultRemove = !defaultUpdate
            && !isUpdatesOnlyFlow
            && !overridden
            && classification.side == .clientOnly
            && classification.isHighConfidence
        let autoChecked = defaultRemove || defaultUpdate
        return Row(
            remotePath: remote.path,
            filename: remote.name,
            size: remote.size,
            sha1: sha1,
            classification: classification,
            versionConflict: conflict,
            latestVersion: latest,
            shouldRemove: defaultRemove,
            shouldUpdate: defaultUpdate,
            isClientOnlyOverridden: overridden,
            autoCheckedAtScan: autoChecked
        )
    }

    /// For the "Review Updates" flow: translate the snapshot's remote
    /// paths into `RemoteFile` stubs the scan pipeline can consume.
    /// We stat the parent folder once to pick up each file's `size`
    /// (needed for the cache key + size display). Missing files are
    /// dropped silently — they probably rotated out between the
    /// background check and the user clicking Review.
    private static func resolveTargetFiles(
        _ paths: [String],
        modsPath: String,
        client: any RemoteFileClient
    ) async -> [RemoteFile] {
        let entries = (try? await client.listDirectory(at: modsPath)) ?? []
        let byName = Dictionary(
            entries.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return paths.compactMap { byName[$0] }
    }

    /// Bidirectional conversion between the app's `LatestVersionInfo`
    /// and the cache's denormalized copy. Two separate types because
    /// the cache lives in MoorMinecraft (can't see the app target's
    /// nested type) and the app flow already has the expanded struct.
    private static func convertToCache(_ info: LatestVersionInfo) -> ScanResultCache.LatestVersionInfo {
        ScanResultCache.LatestVersionInfo(
            versionName: info.versionName,
            versionID: info.versionID,
            filename: info.filename,
            downloadURL: info.downloadURL,
            sha512: info.sha512
        )
    }
    private static func convertLatest(_ info: ScanResultCache.LatestVersionInfo) -> LatestVersionInfo {
        LatestVersionInfo(
            versionName: info.versionName,
            versionID: info.versionID,
            filename: info.filename,
            downloadURL: info.downloadURL,
            sha512: info.sha512
        )
    }

    /// When the classification came from Modrinth, fetch the full project
    /// version list, filter to versions compatible with the server's MC
    /// major.minor + loader, pick the most recently published one, and
    /// return it if it's different from the currently-installed version.
    /// Any failure (network, rate limit, empty list) returns nil silently
    /// — update info is a nice-to-have, not load-bearing.
    private static func checkForUpdate(
        sha1: String?,
        classification: ClientModClassification,
        serverDetection: MinecraftDetection?
    ) async -> LatestVersionInfo? {
        guard let serverDetection else { return nil }
        let client = ModrinthClient()

        // Figure out which Modrinth project + current version ID to
        // check against. Two sources:
        //   - Modrinth-sourced classification already carries both.
        //   - DB-sourced classification (bundled client-only DB) does
        //     NOT short-circuit update discovery: a client-only mod like
        //     Sodium or CutThrough can still have a newer version the
        //     user wants to pick up. So fall through to Modrinth's
        //     `/version_file/{sha1}` lookup even when the DB already
        //     classified the mod.
        let projectID: String
        let currentVersionID: String
        if case .modrinthAPI(let summary) = classification.source {
            projectID = summary.projectID
            currentVersionID = summary.versionID
        } else if let sha1 {
            guard let summary = try? await client.lookupVersionBySHA1(sha1) else {
                return nil
            }
            projectID = summary.projectID
            currentVersionID = summary.versionID
        } else {
            return nil
        }

        do {
            let versions = try await client.getProjectVersions(projectID: projectID)
            let candidates = versions.filter { isCompatible($0, with: serverDetection) }
            guard !candidates.isEmpty else { return nil }
            let sorted = candidates.sorted { ($0.datePublished ?? "") > ($1.datePublished ?? "") }
            guard let newest = sorted.first else { return nil }
            // No update if the currently-installed version IS the newest
            // compatible one.
            if newest.id == currentVersionID { return nil }
            guard let file = newest.files.first else { return nil }
            guard let downloadURL = URL(string: file.url) else { return nil }
            guard let sha512 = file.hashes.sha512 else { return nil }
            let display = newest.versionNumber ?? newest.name ?? newest.id
            return LatestVersionInfo(
                versionName: display,
                versionID: newest.id,
                filename: file.filename,
                downloadURL: downloadURL,
                sha512: sha512
            )
        } catch {
            MoorLog.minecraft.info(
                "Scan update check failed for project \(projectID, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    /// Strict eligibility check for update suggestions: the mod's
    /// declared `game_versions` must include the server's EXACT MC
    /// version (not just major.minor) AND the `loaders` list must
    /// name the server's exact loader. If we're going to replace a
    /// user's installed jar with a newer one, we need certainty —
    /// `CompatibilityChecker`'s fuzzy match is the right default for
    /// warning pills, not the right default for proposing replacements.
    /// See `UpdateEligibility` for the rule + rationale.
    private static func isCompatible(
        _ version: ModrinthClient.VersionResponse,
        with detection: MinecraftDetection
    ) -> Bool {
        UpdateEligibility.isEligible(
            gameVersions: version.gameVersions,
            loaders: version.loaders,
            serverMinecraftVersion: detection.minecraftVersion,
            serverEngine: detection.engine
        )
    }

    /// Reuses the `ProjectSummary` embedded in a Modrinth-sourced
    /// classification to run `CompatibilityChecker`. Mirrors the same
    /// helper on `JarUploadModel` so both flows surface the same pill.
    private static func computeVersionConflict(
        classification: ClientModClassification,
        serverDetection: MinecraftDetection?
    ) -> VersionConflict? {
        guard let serverDetection else { return nil }
        guard case .modrinthAPI(let summary) = classification.source else { return nil }
        let mc = CompatibilityChecker.checkMinecraft(
            serverVersion: serverDetection.minecraftVersion,
            modVersions: summary.gameVersions
        )
        let loader = CompatibilityChecker.checkLoader(
            serverLoader: serverDetection.engine,
            modLoaders: summary.loaders
        )
        let conflict = VersionConflict(mc: mc, loader: loader)
        return conflict.hasMismatch ? conflict : nil
    }

    // MARK: - Apply

    /// Processes both remove + update selections. Update targets have
    /// their OLD jar backed up + removed (same mechanism as a pure
    /// remove) and their NEW version downloaded, SHA-512 verified, and
    /// uploaded into the mods folder. Server-side backup renames handle
    /// backup+removal in one shot; local backup zips the old jars to
    /// Downloads, then the installer does explicit removes.
    /// Applies removals and updates without ever leaving a mod missing or
    /// doubled up:
    /// 1. Download and verify every update locally. Nothing on the server
    ///    has changed yet; a failed download just drops that update.
    /// 2. Upload each verified jar under a hidden temporary name beside its
    ///    target. A failed upload drops that update, and its old jar stays.
    /// 3. Back up, then remove, the old jars: requested removals plus
    ///    updates that staged. If the backup fails, stop: delete the staged
    ///    uploads and change nothing else.
    /// 4. Rename each staged jar to its real name.
    private func applyChanges() async {
        let toRemove = rows.filter { $0.shouldRemove }
        let toUpdate = rows.filter { $0.shouldUpdate && $0.latestVersion != nil }
        guard !toRemove.isEmpty || !toUpdate.isEmpty else {
            phase = .done(summary: SummaryDisplay(
                removed: 0, updated: 0,
                skipped: rows.count, failures: [],
                backupArchiveURL: nil, serverBackupPath: nil
            ))
            return
        }

        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()

            var failures: [SummaryDisplay.FailureRow] = []
            var backupArchiveURL: URL? = nil
            var serverBackupPath: String? = nil

            // 1–2. Prepare updates: download, verify, stage under a hidden name.
            struct Staged {
                let row: Row
                let tempPath: String
                let finalPath: String
            }
            var staged: [Staged] = []
            if !toUpdate.isEmpty {
                let downloader = URLSessionDownloader()
                phase = .applying(step: .downloadingUpdates, done: 0, total: toUpdate.count)
                for (idx, row) in toUpdate.enumerated() {
                    if Task.isCancelled { break }
                    guard let info = row.latestVersion else { continue }
                    phase = .applying(step: .downloadingUpdates, done: idx, total: toUpdate.count)
                    let parent = (row.remotePath as NSString).deletingLastPathComponent
                    let finalPath = Self.joining(info.filename, under: parent)
                    let tempPath = Self.joining(RemoteTempNaming.temporaryName(for: info.filename), under: parent)
                    do {
                        let localURL = try await downloader.download(info.downloadURL)
                        defer { try? FileManager.default.removeItem(at: localURL) }
                        guard try HashVerifier.verifySHA512(of: localURL, matches: info.sha512) else {
                            failures.append(SummaryDisplay.FailureRow(
                                path: row.remotePath,
                                reason: "The download was corrupted, so this mod wasn't updated."
                            ))
                            continue
                        }
                        phase = .applying(step: .uploadingUpdates, done: idx, total: toUpdate.count)
                        try await client.uploadFile(at: localURL, to: tempPath)
                        staged.append(Staged(row: row, tempPath: tempPath, finalPath: finalPath))
                    } catch {
                        try? await client.remove(at: tempPath)
                        failures.append(SummaryDisplay.FailureRow(
                            path: row.remotePath,
                            reason: "Update failed, the current version was kept: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                }
            }

            // 3. Back up and remove old jars: removals plus staged updates.
            let oldRows = toRemove + staged.map(\.row)
            let allOldTargets = oldRows.map {
                ModUpdatePlan.BackupTarget(remotePath: $0.remotePath, filename: $0.filename)
            }
            var oldJarsRemoved = allOldTargets.isEmpty
            if !allOldTargets.isEmpty && !Task.isCancelled {
                phase = .applying(step: .backingUp, done: 0, total: allOldTargets.count)
                if serverSideBackup {
                    let backupsRoot = Self.joining("backups", under: resolvedMinecraftRootPath())
                    let subfolder = ModBackup.suggestedServerBackupSubfolder(kind: "scan")
                    do {
                        // Moves the old jars into the backup folder.
                        let result = try await modBackup.moveToServerBackup(
                            targets: allOldTargets,
                            client: client,
                            backupsRootPath: backupsRoot,
                            subfolderName: subfolder,
                            onProgress: { [weak self] done, total in
                                Task { @MainActor [weak self] in
                                    self?.phase = .applying(step: .removing, done: done, total: total)
                                }
                            }
                        )
                        serverBackupPath = result.directoryPath
                        oldJarsRemoved = true
                        _ = await BackupRotation().apply(rootBackupsPath: backupsRoot, client: client)
                    } catch {
                        failures.append(SummaryDisplay.FailureRow(
                            path: "<backup>",
                            reason: "Server-side backup failed, so nothing was removed or updated: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                } else {
                    let localZipURL = Self.backupDestinationURL(nickname: connection.nickname)
                    do {
                        try await modBackup.backup(
                            targets: allOldTargets,
                            client: client,
                            destination: localZipURL,
                            onProgress: { [weak self] done, total in
                                Task { @MainActor [weak self] in
                                    self?.phase = .applying(step: .backingUp, done: done, total: total)
                                }
                            }
                        )
                        backupArchiveURL = localZipURL
                        phase = .applying(step: .removing, done: 0, total: allOldTargets.count)
                        for (idx, target) in allOldTargets.enumerated() {
                            do {
                                try await client.remove(at: target.remotePath)
                            } catch {
                                failures.append(SummaryDisplay.FailureRow(
                                    path: target.remotePath,
                                    reason: HumanErrorFormatter.describe(error)
                                ))
                            }
                            phase = .applying(step: .removing, done: idx + 1, total: allOldTargets.count)
                        }
                        oldJarsRemoved = true
                    } catch {
                        failures.append(SummaryDisplay.FailureRow(
                            path: "<backup>",
                            reason: "Local backup failed, so nothing was removed or updated: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                }
            }

            // 4. Put staged jars in place, or discard them if the old ones
            //    are still there (a doubled-up mod crashes the server).
            var updatedCount = 0
            var successfullyUpdatedPaths: [String] = []
            for item in staged {
                guard oldJarsRemoved, !failures.contains(where: { $0.path == item.row.remotePath }) else {
                    try? await client.remove(at: item.tempPath)
                    continue
                }
                do {
                    try await client.rename(from: item.tempPath, to: item.finalPath)
                    updatedCount += 1
                    successfullyUpdatedPaths.append(item.row.remotePath)
                    if let scanCache {
                        await scanCache.remove(ScanResultCache.Key(filename: item.row.filename, size: item.row.size))
                    }
                } catch {
                    try? await client.remove(at: item.tempPath)
                    failures.append(SummaryDisplay.FailureRow(
                        path: item.row.remotePath,
                        reason: "Couldn't put the new version in place; the old one is in the backup. \(HumanErrorFormatter.describe(error))"
                    ))
                }
            }

            await client.disconnect()

            phase = .applying(step: .signalling, done: 0, total: 1)
            let modsParent = Self.joining("mods", under: resolvedMinecraftRootPath())
            await domains.signalPathRefresh(connectionID: connection.id, path: modsParent)

            let removedCount = oldJarsRemoved
                ? toRemove.count - failures.filter { failure in
                    toRemove.contains(where: { $0.remotePath == failure.path })
                }.count
                : 0
            phase = .done(summary: SummaryDisplay(
                removed: removedCount,
                updated: updatedCount,
                skipped: rows.count - toRemove.count - toUpdate.count,
                failures: failures,
                backupArchiveURL: backupArchiveURL,
                serverBackupPath: serverBackupPath
            ))
            if !successfullyUpdatedPaths.isEmpty {
                onSuccessfulUpdates?(successfullyUpdatedPaths)
            }
            cleanupTempRoot()
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    // MARK: - Helpers

    private func resolvedMinecraftRootPath() -> String {
        if let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        ) {
            return detection.rootPath
        }
        return connection.defaultRemotePath.map { $0.isEmpty ? "/" : $0 } ?? "/"
    }

    private func cleanupTempRoot() {
        if let tempRootURL { try? FileManager.default.removeItem(at: tempRootURL) }
        tempRootURL = nil
    }

    static func joining(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }

    static func backupDestinationURL(nickname: String, at date: Date = Date()) -> URL {
        let downloads = ModBackup.realDownloadsDirectory()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        let cleaned = "\(nickname)-scan-removed-\(stamp)".replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }
}
