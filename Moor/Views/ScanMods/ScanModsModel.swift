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
    private var activeTask: Task<Void, Never>?
    private var tempRootURL: URL?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        detector: ClientModDetector = ClientModDetector(),
        modBackup: ModBackup = ModBackup(),
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.detector = detector
        self.modBackup = modBackup
        self.advisoryRequester = advisoryRequester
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

            let entries: [RemoteFile]
            do {
                entries = try await client.listDirectory(at: modsPath)
            } catch {
                phase = .listFailed(message: "Could not list \(modsPath): \(HumanErrorFormatter.describe(error))")
                return
            }

            let jars = entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".jar") }
            guard !jars.isEmpty else {
                phase = .done(summary: SummaryDisplay(
                    removed: 0, updated: 0, skipped: 0, failures: [],
                    backupArchiveURL: nil, serverBackupPath: nil
                ))
                return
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
            var scannedRows: [Row] = []
            var completed = 0
            await withTaskGroup(of: Row?.self) { group in
                let limit = max(1, min(4, jars.count))
                var iterator = jars.makeIterator()
                for _ in 0..<limit {
                    if let next = iterator.next() {
                        group.addTask { [weak self] in
                            await self?.scanOne(remote: next, client: client, detection: cachedDetection)
                        }
                    }
                }
                while let result = await group.next() {
                    completed += 1
                    if let row = result {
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
                    if let next = iterator.next() {
                        group.addTask { [weak self] in
                            await self?.scanOne(remote: next, client: client, detection: cachedDetection)
                        }
                    }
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
            classification: classification,
            serverDetection: detection
        )
        let defaultRemove = classification.side == .clientOnly && classification.isHighConfidence
        // "Auto-checked" = any signal that makes this row relevant to
        // the user's action now: either we flagged it for removal, or
        // there's an update available. These rows stay at the top of
        // the list so the user's eye lands on them first.
        let autoChecked = defaultRemove || (latest != nil)
        return Row(
            remotePath: remote.path,
            filename: remote.name,
            size: remote.size,
            classification: classification,
            versionConflict: conflict,
            latestVersion: latest,
            shouldRemove: defaultRemove,
            autoCheckedAtScan: autoChecked
        )
    }

    /// When the classification came from Modrinth, fetch the full project
    /// version list, filter to versions compatible with the server's MC
    /// major.minor + loader, pick the most recently published one, and
    /// return it if it's different from the currently-installed version.
    /// Any failure (network, rate limit, empty list) returns nil silently
    /// — update info is a nice-to-have, not load-bearing.
    private static func checkForUpdate(
        classification: ClientModClassification,
        serverDetection: MinecraftDetection?
    ) async -> LatestVersionInfo? {
        guard let serverDetection else { return nil }
        guard case .modrinthAPI(let summary) = classification.source else { return nil }
        let client = ModrinthClient()
        do {
            let versions = try await client.getProjectVersions(projectID: summary.projectID)
            let candidates = versions.filter { isCompatible($0, with: serverDetection) }
            guard !candidates.isEmpty else { return nil }
            let sorted = candidates.sorted { ($0.datePublished ?? "") > ($1.datePublished ?? "") }
            guard let newest = sorted.first else { return nil }
            // No update if the currently-installed version IS the newest
            // compatible one.
            if newest.id == summary.versionID { return nil }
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
                "Scan update check failed for project \(summary.projectID, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    /// Checks Modrinth version metadata against the server's detected MC
    /// major.minor + loader. Matches the same rules `CompatibilityChecker`
    /// uses so the "latest" update is one that would actually load on
    /// this server.
    private static func isCompatible(
        _ version: ModrinthClient.VersionResponse,
        with detection: MinecraftDetection
    ) -> Bool {
        if case .compatible = CompatibilityChecker.checkMinecraft(
            serverVersion: detection.minecraftVersion,
            modVersions: version.gameVersions
        ) {} else { return false }
        if case .compatible = CompatibilityChecker.checkLoader(
            serverLoader: detection.engine,
            modLoaders: version.loaders
        ) {} else { return false }
        return true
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

            // Both removes and update-targets share the same backup path.
            // For updates, the "old jar" is what gets backed up; the new
            // jar is uploaded afterward under its own filename.
            let allOldTargets: [ModUpdatePlan.BackupTarget] =
                (toRemove + toUpdate).map {
                    ModUpdatePlan.BackupTarget(remotePath: $0.remotePath, filename: $0.filename)
                }
            var failures: [SummaryDisplay.FailureRow] = []
            var backupArchiveURL: URL? = nil
            var serverBackupPath: String? = nil

            if !allOldTargets.isEmpty {
                if serverSideBackup {
                    phase = .applying(step: .backingUp, done: 0, total: allOldTargets.count)
                    let backupsRoot = Self.joining("backups", under: resolvedMinecraftRootPath())
                    let subfolder = ModBackup.suggestedServerBackupSubfolder(kind: "scan")
                    do {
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
                        // Keep the N most-recent scan backups, prune the
                        // rest. Best-effort — failures are logged, never
                        // fail the apply. Errors are never user-facing.
                        _ = await BackupRotation().apply(
                            rootBackupsPath: backupsRoot,
                            client: client
                        )
                    } catch {
                        failures.append(SummaryDisplay.FailureRow(
                            path: "<backup>",
                            reason: "Server-side backup failed: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                } else {
                    phase = .applying(step: .backingUp, done: 0, total: allOldTargets.count)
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
                            if Task.isCancelled { break }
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
                    } catch {
                        failures.append(SummaryDisplay.FailureRow(
                            path: "<backup>",
                            reason: "Local backup failed: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                }
            }

            // Updates: download the newer Modrinth jar, SHA-512 verify,
            // upload under the new filename at the same directory.
            var updatedCount = 0
            if !toUpdate.isEmpty {
                let downloader = URLSessionDownloader()
                phase = .applying(step: .downloadingUpdates, done: 0, total: toUpdate.count)
                for (idx, row) in toUpdate.enumerated() {
                    if Task.isCancelled { break }
                    guard let info = row.latestVersion else { continue }
                    do {
                        phase = .applying(step: .downloadingUpdates, done: idx, total: toUpdate.count)
                        let localURL = try await downloader.download(info.downloadURL)
                        defer { try? FileManager.default.removeItem(at: localURL) }
                        let ok = try HashVerifier.verifySHA512(of: localURL, matches: info.sha512)
                        if !ok {
                            failures.append(SummaryDisplay.FailureRow(
                                path: row.remotePath,
                                reason: "SHA-512 mismatch on downloaded update"
                            ))
                            continue
                        }
                        phase = .applying(step: .uploadingUpdates, done: idx, total: toUpdate.count)
                        let parent = (row.remotePath as NSString).deletingLastPathComponent
                        let newRemotePath = Self.joining(info.filename, under: parent)
                        try await client.uploadFile(at: localURL, to: newRemotePath)
                        updatedCount += 1
                    } catch {
                        failures.append(SummaryDisplay.FailureRow(
                            path: row.remotePath,
                            reason: "Update failed: \(HumanErrorFormatter.describe(error))"
                        ))
                    }
                    phase = .applying(step: .uploadingUpdates, done: idx + 1, total: toUpdate.count)
                }
            }

            await client.disconnect()

            // Refresh Finder's view of the mods folder so both removed
            // and updated jars surface without a manual reload.
            phase = .applying(step: .signalling, done: 0, total: 1)
            let modsParent = Self.joining("mods", under: resolvedMinecraftRootPath())
            await domains.signalPathRefresh(connectionID: connection.id, path: modsParent)

            let removedCount = toRemove.count
                - failures.filter { failure in
                    toRemove.contains(where: { $0.remotePath == failure.path })
                }.count
            phase = .done(summary: SummaryDisplay(
                removed: removedCount,
                updated: updatedCount,
                skipped: rows.count - toRemove.count - toUpdate.count,
                failures: failures,
                backupArchiveURL: backupArchiveURL,
                serverBackupPath: serverBackupPath
            ))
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
