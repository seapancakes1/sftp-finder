import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

@MainActor
final class ModpackInstallModel: ObservableObject {
    enum Phase {
        case reading
        case readFailed(message: String)
        case planning(packName: String)
        case checkingVersions(packName: String, done: Int, total: Int)
        case preview(index: ModrinthIndex, plan: ModUpdatePlan, overrideCount: Int)
        case installing(progress: ModpackInstaller.Progress)
        case done(summary: SummaryDisplay)
        case failed(message: String)
    }

    /// Flattened summary the sheet can read without reaching into the actor.
    struct SummaryDisplay: Equatable {
        let installed: Int
        let updated: Int
        let alreadyInstalled: Int
        let overridesCopied: Int
        let orphansRemoved: Int
        let failures: [FailureRow]
        let backupArchiveURL: URL?
        let serverBackupDirectoryPath: String?

        struct FailureRow: Equatable, Identifiable {
            let id: UUID = UUID()
            let path: String
            let reason: String
        }
    }

    // MARK: Published state

    @Published var phase: Phase = .reading
    /// Set of `incoming.path` strings selected for install. Preview toggles
    /// bind against this; install-time filters the plan by it. Defaults are
    /// populated when entering `.preview` (client-only mods start unchecked).
    @Published var selectedPaths: Set<String> = []
    /// Snapshot of which paths were auto-selected the moment the preview
    /// opened. Immutable for the life of the sheet — drives the "relevant
    /// rows first" sort so rows don't shuffle as the user toggles.
    private(set) var initiallyAutoSelectedPaths: Set<String> = []
    @Published var includeOverrides: Bool = true
    /// Client-only conflicts keyed by `incoming.path`. A mod lands here if
    /// any of these catch it:
    ///   1. folder convention (shaderpacks/, resourcepacks/, …)
    ///   2. bundled curated client-only DB (SHA-1 or filename-prefix)
    ///   3. Modrinth `/version_file/{sha1}` lookup returning
    ///      `server_side == "unsupported"`
    /// Sheet renders a "Client-only" pill on flagged rows and they start
    /// unchecked in the default selection. User can force-check to upload
    /// anyway.
    @Published var clientOnlyConflicts: [String: ClientModClassification] = [:]
    /// Version-compatibility conflicts keyed by `incoming.path`. Populated
    /// when a mod's Modrinth-declared `game_versions` / `loaders` don't
    /// match the server's detected MC version + engine. Informational —
    /// doesn't affect default selection.
    @Published var versionConflicts: [String: VersionConflict] = [:]
    /// True when the modpack manifest's pack-wide MC version doesn't match
    /// the server's detected MC version (by major.minor). Sheet renders a
    /// banner when set.
    @Published var packWideMCMismatch: PackWideMCMismatch?

    struct PackWideMCMismatch: Sendable, Equatable {
        let packVersion: String
        let serverVersion: String
    }
    /// Remote paths of server jars the user selected for removal because
    /// the new modpack doesn't reference them. Default: empty (nothing
    /// removed unless user explicitly opts in). Pre-install confirmation
    /// alert fires when this set is non-empty.
    @Published var selectedOrphanPaths: Set<String> = []
    /// When true, backup = server-side rename into `<root>/backups/` — no
    /// local download. Default: on. Matches the ScanModsModel behavior.
    @Published var useServerSideBackup: Bool = true
    /// Drives the "Are you sure you want to remove N jars?" alert shown
    /// right before install kicks off when `selectedOrphanPaths` is
    /// non-empty. The sheet binds its `.alert` to this.
    @Published var pendingOrphanConfirmation: OrphanConfirmation?

    struct OrphanConfirmation: Identifiable, Equatable {
        let id: UUID = UUID()
        let count: Int
    }

    // MARK: Inputs

    let connection: ServerConnection
    let mrpackURL: URL

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let installer: ModpackInstaller
    private let reader: MRPackReader
    /// Same pattern as `ScanModsModel` — injected by the VM so the model
    /// can describe the restart-advisory without knowing about the VM.
    private let advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)?
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        mrpackURL: URL,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        installer: ModpackInstaller = ModpackInstaller(),
        reader: MRPackReader = MRPackReader(),
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.connection = connection
        self.mrpackURL = mrpackURL
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.installer = installer
        self.reader = reader
        self.advisoryRequester = advisoryRequester
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.readAndPlan()
        }
    }

    func confirmInstall() {
        guard case .preview = phase else { return }
        // If the user has selected any orphans for removal, interrupt with
        // a confirmation alert. Actual install kicks off via
        // `proceedWithInstall()` after the user OKs.
        if !selectedOrphanPaths.isEmpty {
            pendingOrphanConfirmation = OrphanConfirmation(count: selectedOrphanPaths.count)
            return
        }
        proceedWithInstall()
    }

    /// Second stage — skipping or past the orphan confirmation. Kicks off
    /// the actual install with the filtered plan + orphan removal list,
    /// after the restart-advisory is acknowledged (or suppressed for the
    /// session).
    func proceedWithInstall() {
        guard case .preview(let index, let fullPlan, _) = phase else { return }
        pendingOrphanConfirmation = nil
        let filtered = Self.filterPlan(fullPlan, selection: selectedPaths)
        let orphanTargets = fullPlan.orphans
            .filter { selectedOrphanPaths.contains($0.remotePath) }
            .map { ModUpdatePlan.BackupTarget(remotePath: $0.remotePath, filename: $0.filename) }

        let kickoff: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.activeTask?.cancel()
            self.activeTask = Task { [weak self] in
                await self?.runInstall(index: index, plan: filtered, orphanTargets: orphanTargets)
            }
        }
        guard let advisoryRequester else {
            kickoff()
            return
        }
        let request = buildAdvisoryRequest(
            packName: index.name,
            installs: filtered.decisions.count,
            orphans: orphanTargets.count
        )
        advisoryRequester(request, kickoff)
    }

    private func buildAdvisoryRequest(
        packName: String,
        installs: Int,
        orphans: Int
    ) -> RestartAdvisory.Request {
        var summary: [String] = []
        if installs > 0 {
            summary.append("Install \(installs) file\(installs == 1 ? "" : "s") from \"\(packName)\"")
        }
        if orphans > 0 {
            summary.append("Remove \(orphans) orphan jar\(orphans == 1 ? "" : "s") not in the new pack")
        }
        if includeOverrides {
            summary.append("Copy override files")
        }
        return RestartAdvisory.Request(
            connectionID: connection.id,
            operation: .modpackInstall,
            title: "Stop the server before installing",
            changeSummary: summary,
            bodyText: "Modpack installs replace jars in mods/ and can overwrite files elsewhere in the server. Stop the server in your host panel first, then continue here."
        )
    }

    func cancelOrphanConfirmation() {
        pendingOrphanConfirmation = nil
    }

    // MARK: - Orphan selection helpers

    func toggleOrphanRemoval(path: String) {
        if selectedOrphanPaths.contains(path) {
            selectedOrphanPaths.remove(path)
        } else {
            selectedOrphanPaths.insert(path)
        }
    }

    func selectAllOrphans(in plan: ModUpdatePlan) {
        selectedOrphanPaths = Set(plan.orphans.map(\.remotePath))
    }

    func deselectAllOrphans() {
        selectedOrphanPaths.removeAll()
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    func toggleSelection(path: String) {
        if selectedPaths.contains(path) {
            selectedPaths.remove(path)
        } else {
            selectedPaths.insert(path)
        }
    }

    func selectAll(in plan: ModUpdatePlan) {
        selectedPaths = Set(plan.decisions.map(\.incoming.path))
    }

    func deselectAll() {
        selectedPaths.removeAll()
    }

    func selectDefaults(in plan: ModUpdatePlan) {
        selectedPaths = Set(plan.decisions.compactMap { decision -> String? in
            guard decision.incoming.shouldInstallOnServer else { return nil }
            if case .alreadyInstalled = decision.classification { return nil }
            if clientOnlyConflicts[decision.incoming.path] != nil { return nil }
            return decision.incoming.path
        })
    }

    /// Selects only the incoming mods that are classified as an update of an
    /// already-installed jar. Useful for "just refresh the versions that
    /// changed, don't re-touch anything else."
    func selectUpdatesOnly(in plan: ModUpdatePlan) {
        selectedPaths = Set(plan.decisions.compactMap { decision -> String? in
            if case .replacingExistingVersion = decision.classification {
                return decision.incoming.path
            }
            return nil
        })
    }

    // MARK: - Phases

    private func readAndPlan() async {
        phase = .reading
        // Read the manifest first — fully local work.
        let index: ModrinthIndex
        do {
            index = try reader.readIndex(from: mrpackURL)
        } catch let err as MRPackError {
            phase = .readFailed(message: Self.describe(err))
            return
        } catch {
            phase = .readFailed(message: HumanErrorFormatter.describe(error))
            return
        }
        phase = .planning(packName: index.name)

        // Use the detected Minecraft-install root (which may be a subfolder
        // under `defaultRemotePath` — the detector finds it via the
        // subfolder fallback for panels that drop you in a home/container
        // directory). Falling back to `defaultRemotePath` alone lists the
        // wrong mods/ folder and mis-classifies every file as "new", plus
        // uploads later would land in the wrong place.
        let rootPath = resolvedMinecraftRootPath()

        // Pre-list the server mods folder so the plan knows what's already
        // there. Graceful if the folder doesn't exist yet (just plan with an
        // empty existing set).
        let existing: [ExistingRemoteFile]
        do {
            existing = try await listServerMods(rootPath: rootPath)
        } catch {
            // Soft failure — fall back to an empty set so the user can still
            // install on a fresh server.
            MoorLog.minecraft.info(
                "Could not list server mods for update plan: \(String(describing: error), privacy: .public)"
            )
            existing = []
        }

        let plan = ModUpdatePlanner.plan(
            selected: index.files,
            existing: existing,
            rootPath: rootPath
        )
        let overrideCount = (try? reader.listOverrides(from: mrpackURL).count) ?? 0

        // Client-only detection runs in two phases so we only default-select
        // mods that are actually safe to install on the server.
        //
        // Phase A (sync, local): path convention + bundled DB. Catches
        // shaderpacks/resourcepacks by path and the ~100 most-downloaded
        // client-only mods by SHA-1 / filename prefix.
        //
        // Phase B (async, Modrinth): one `/version_file/{sha1}` lookup per
        // remaining file. Returns authoritative `server_side` AND the
        // game_versions + loaders we use for compat pills — two signals
        // for one network hit.
        //
        // Must run BEFORE default selection so flagged rows start unchecked.
        let database = ClientOnlyModsDatabase.shared
        let dbDetector = ClientModDetector(database: database, modrinthClient: nil)
        var clientOnlyByPath: [String: ClientModClassification] = [:]
        var needsNetwork: [ModrinthIndex.FileEntry] = []
        for decision in plan.decisions {
            let file = decision.incoming
            guard file.shouldInstallOnServer else { continue }
            if let folder = ClientOnlyFolderConvention.match(path: file.path) {
                clientOnlyByPath[file.path] = ClientModClassification(
                    side: .clientOnly,
                    source: .pathConvention(folder: folder)
                )
                continue
            }
            let filename = (file.path as NSString).lastPathComponent
            let classification = dbDetector.classifyByDatabase(sha1: file.hashes.sha1, filename: filename)
            if classification.side == .clientOnly {
                clientOnlyByPath[file.path] = classification
                continue
            }
            // Not flagged locally — defer to Modrinth for the authoritative
            // verdict. The same call yields version info, so the version-
            // compat pills piggyback on this lookup.
            needsNetwork.append(file)
        }

        // Orphans: existing server jars the new modpack doesn't include.
        // Default selection is empty — user must opt in explicitly (safer
        // default; they also get a confirmation dialog on Install).
        selectedOrphanPaths = []
        // Overrides default: ON for a fresh server (no existing mods), OFF
        // when the mods folder already has content (update scenario) —
        // overrides typically include configs the user may have tuned, and
        // we don't want to clobber them by default on a re-install.
        let isUpdateScenario = !existing.isEmpty
        includeOverrides = overrideCount > 0 && !isUpdateScenario

        // Pack-wide MC mismatch banner: compare the pack's declared MC
        // version (from the manifest) against the server's detected MC
        // version by major.minor. Only fires when we have both — unknown
        // server version + unknown pack version both yield no banner.
        let serverDetection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        if let packMC = index.minecraftVersion,
           let serverMC = serverDetection?.minecraftVersion,
           CompatibilityChecker.majorMinor(of: packMC) != CompatibilityChecker.majorMinor(of: serverMC) {
            packWideMCMismatch = PackWideMCMismatch(packVersion: packMC, serverVersion: serverMC)
        } else {
            packWideMCMismatch = nil
        }

        // Phase B: Modrinth pass. Batched 4-wide. Populates both
        // `clientOnlyByPath` (for `server_side == "unsupported"`) and
        // `versionConflicts` (for MC / loader mismatch). Failures are
        // silently skipped — offline / rate-limited / unknown-to-Modrinth
        // files just don't get pills.
        phase = .checkingVersions(packName: index.name, done: 0, total: needsNetwork.count)
        if !needsNetwork.isEmpty {
            await performModrinthPass(
                files: needsNetwork,
                serverDetection: serverDetection,
                clientOnlyByPath: &clientOnlyByPath
            )
        }

        clientOnlyConflicts = clientOnlyByPath

        // Final default selection: every server-safe mod that isn't already
        // installed AND isn't flagged as client-only by any of the three
        // signals above. Explicitly excluded:
        //   - manifest's `env.server == "unsupported"`
        //   - already-installed (hash match on server side)
        //   - client-only-flagged (path / DB / Modrinth)
        // User can force-check any row to override.
        selectedPaths = Set(plan.decisions.compactMap { decision -> String? in
            guard decision.incoming.shouldInstallOnServer else { return nil }
            if case .alreadyInstalled = decision.classification { return nil }
            if clientOnlyByPath[decision.incoming.path] != nil { return nil }
            return decision.incoming.path
        })
        // Freeze the initial auto-select set so the sheet can sort
        // relevant rows to the top and keep them there regardless of
        // subsequent user toggles.
        initiallyAutoSelectedPaths = selectedPaths

        phase = .preview(index: index, plan: plan, overrideCount: overrideCount)
    }

    /// Runs one Modrinth `/version_file/{sha1}` lookup per file and extracts
    /// two signals per result:
    ///   - `server_side == "unsupported"` → client-only classification
    ///     (written into the caller's `clientOnlyByPath` dict)
    ///   - game_versions + loaders → version conflict (written into
    ///     `versionConflicts` when mismatched)
    ///
    /// Batched 4-wide. Failures are silently skipped — offline / rate-
    /// limited / unknown-to-Modrinth files just don't get pills. Runs even
    /// without a server detection so the client-only signal still fires.
    private func performModrinthPass(
        files: [ModrinthIndex.FileEntry],
        serverDetection: MinecraftDetection?,
        clientOnlyByPath: inout [String: ClientModClassification]
    ) async {
        let client = ModrinthClient()
        var done = 0
        let total = files.count
        let concurrency = 4

        await withTaskGroup(of: (String, ClientModClassification?, VersionConflict?).self) { group in
            var iterator = files.makeIterator()
            for _ in 0..<min(concurrency, total) {
                if let next = iterator.next() {
                    group.addTask { await Self.lookupOne(file: next, client: client, serverDetection: serverDetection) }
                }
            }
            while let result = await group.next() {
                done += 1
                phase = .checkingVersions(packName: "", done: done, total: total)
                if let classification = result.1 {
                    clientOnlyByPath[result.0] = classification
                }
                if let conflict = result.2, conflict.hasMismatch {
                    versionConflicts[result.0] = conflict
                }
                if let next = iterator.next() {
                    group.addTask { await Self.lookupOne(file: next, client: client, serverDetection: serverDetection) }
                }
            }
        }
    }

    private static func lookupOne(
        file: ModrinthIndex.FileEntry,
        client: ModrinthClient,
        serverDetection: MinecraftDetection?
    ) async -> (String, ClientModClassification?, VersionConflict?) {
        do {
            guard let summary = try await client.lookupVersionBySHA1(file.hashes.sha1) else {
                return (file.path, nil, nil)
            }
            let side: ClientModClassification.Side
            switch summary.serverSide.lowercased() {
            case "unsupported": side = .clientOnly
            case "required", "optional": side = .serverSafe
            default: side = .unknown
            }
            let classification: ClientModClassification? = (side == .clientOnly)
                ? ClientModClassification(side: .clientOnly, source: .modrinthAPI(summary: summary))
                : nil
            let versionConflict: VersionConflict?
            if let serverDetection {
                let mc = CompatibilityChecker.checkMinecraft(
                    serverVersion: serverDetection.minecraftVersion,
                    modVersions: summary.gameVersions
                )
                let loader = CompatibilityChecker.checkLoader(
                    serverLoader: serverDetection.engine,
                    modLoaders: summary.loaders
                )
                versionConflict = VersionConflict(mc: mc, loader: loader)
            } else {
                versionConflict = nil
            }
            return (file.path, classification, versionConflict)
        } catch {
            return (file.path, nil, nil)
        }
    }

    private func runInstall(
        index: ModrinthIndex,
        plan: ModUpdatePlan,
        orphanTargets: [ModUpdatePlan.BackupTarget]
    ) async {
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()

            // Same detection-aware root as the planning phase. Critical —
            // uploads would otherwise land outside the server's real
            // Minecraft install.
            let rootPath = resolvedMinecraftRootPath()
            let hasBackupTargets = !plan.backupTargets.isEmpty || !orphanTargets.isEmpty
            let backupDestination: URL? = (hasBackupTargets && !useServerSideBackup)
                ? ModBackup.suggestedDestinationURL(nickname: connection.nickname)
                : nil
            let serverBackupsRoot = Self.joining("backups", under: rootPath)
            let serverBackupSubfolder = (hasBackupTargets && useServerSideBackup)
                ? ModBackup.suggestedServerBackupSubfolder(kind: "modpack")
                : nil

            phase = .installing(progress: ModpackInstaller.Progress(
                phase: .preparing, filesDone: 0, filesTotal: 0, currentFile: nil
            ))

            let summary = await installer.install(
                plan: plan,
                includeOverrides: includeOverrides,
                orphansToRemove: orphanTargets,
                useServerSideBackup: useServerSideBackup && hasBackupTargets,
                serverBackupSubfolder: serverBackupSubfolder,
                serverBackupsRootPath: useServerSideBackup ? serverBackupsRoot : nil,
                mrpackURL: mrpackURL,
                client: client,
                rootPath: rootPath,
                concurrency: 4,
                backupDestination: backupDestination,
                progress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.phase = .installing(progress: progress)
                    }
                }
            )

            // Prune old modpack backups so they don't accumulate. Best-
            // effort — rotation failures are logged + swallowed. Only
            // runs on the server-side backup path; local-zip backups
            // rotate in the user's Downloads folder (out of scope).
            if useServerSideBackup && hasBackupTargets {
                _ = await BackupRotation().apply(
                    rootBackupsPath: serverBackupsRoot,
                    client: client
                )
            }

            await client.disconnect()
            // Signal re-enumeration for every directory the installer actually
            // wrote to (mods/, each overrides subpath, etc.) plus the server
            // root. `signalServerRefresh` alone only refreshes the root
            // enumerator — nested folders the user has open in Finder would
            // stay stale because the installer bypasses the File Provider
            // extension and writes directly over SFTP/FTP.
            await domains.signalPathsRefresh(
                connectionID: connection.id,
                paths: summary.touchedParentPaths
            )

            phase = .done(summary: SummaryDisplay(
                installed: summary.installed,
                updated: summary.updated,
                alreadyInstalled: summary.alreadyInstalled,
                overridesCopied: summary.overridesCopied,
                orphansRemoved: summary.orphansRemoved,
                failures: summary.failures.map {
                    SummaryDisplay.FailureRow(path: $0.path, reason: Self.reasonString(for: $0))
                },
                backupArchiveURL: summary.backupArchiveURL,
                serverBackupDirectoryPath: summary.serverBackupDirectoryPath
            ))
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    static func joining(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }

    // MARK: - Root-path resolution

    /// Resolves the remote path where this connection's Minecraft instance
    /// actually lives. Prefers the cached `MinecraftDetection.rootPath`
    /// (populated by `MinecraftServerTypeDetector`, which looks one level
    /// deep when the configured root doesn't itself match). Falls back to
    /// `connection.defaultRemotePath` when no detection cache is present —
    /// in which case the user probably hasn't run Test Connection yet.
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

    // MARK: - Server mods listing

    private func listServerMods(rootPath: String) async throws -> [ExistingRemoteFile] {
        let credentials = try vault.resolve(for: connection)
        let client = try RemoteFileClientFactory.make(
            connection: connection,
            credentials: credentials,
            knownHosts: knownHosts
        )
        try await client.connect()
        let modsPath = (rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath) + "/mods"
        let files: [RemoteFile]
        do {
            files = try await client.listDirectory(at: modsPath)
        } catch {
            await client.disconnect()
            // mods/ might not exist yet; treat as empty.
            return []
        }
        await client.disconnect()
        return files.compactMap { remote in
            guard !remote.isDirectory else { return nil }
            return ExistingRemoteFile(
                remotePath: remote.path,
                filename: remote.name,
                size: remote.size,
                sha512: nil
            )
        }
    }

    // MARK: - Helpers

    private static func filterPlan(_ full: ModUpdatePlan, selection: Set<String>) -> ModUpdatePlan {
        let decisions = full.decisions.filter { selection.contains($0.incoming.path) }
        var backupTargets: [ModUpdatePlan.BackupTarget] = []
        for decision in decisions {
            if case .replacingExistingVersion(let oldPath, let oldFilename) = decision.classification {
                backupTargets.append(.init(remotePath: oldPath, filename: oldFilename))
            }
        }
        return ModUpdatePlan(decisions: decisions, backupTargets: backupTargets)
    }

    private static func reasonString(for outcome: ModpackInstaller.Outcome) -> String {
        if case .failed(let reason) = outcome.status { return reason }
        return "unknown"
    }

    private static func describe(_ error: MRPackError) -> String {
        switch error {
        case .unsafePath(let p): return "Unsafe path in manifest: \(p)"
        case .indexMissing: return "modrinth.index.json missing from the .mrpack"
        case .readFailed(let m): return "Couldn't read .mrpack: \(m)"
        case .missingDownloadURL(let p): return "No download URL for \(p)"
        case .hashMismatch(let p): return "Hash mismatch for \(p)"
        case .downloadFailed(let p, let m): return "Download failed for \(p): \(m)"
        case .unsupportedFormatVersion(let v): return "Unsupported formatVersion \(v)"
        case .unsupportedGame(let g): return "Unsupported game \"\(g)\""
        }
    }
}
