import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Audits the `plugins/` folder of a Paper/Spigot/Bukkit (or hybrid
/// Mohist/Arclight) server: lists every jar, shows each as a plain row
/// with filename + size, and lets the user remove ones they don't want.
///
/// Differs from `ScanModsModel` in three ways:
/// 1. No classification — plugins are always server-side; there's no
///    "client-only" concept to flag.
/// 2. No update detection — Modrinth coverage for plugins is too low to
///    be useful; the dominant ecosystems (Hangar, SpigotMC) have
///    limited/no public APIs. See M7 plan for the scope decision.
/// 3. No streaming hash — without classification we don't need the
///    SHA-1, so listing alone is the whole scan.
///
/// Shared with `ScanModsModel`: backup path (`ModBackup.moveToServerBackup`
/// with kind `plugin-scan`), backup rotation, advisory integration.
@MainActor
final class ScanPluginsModel: ObservableObject {
    enum Phase {
        case listing
        case listFailed(message: String)
        case results
        case applying(step: ApplyStep, done: Int, total: Int)
        case done(summary: SummaryDisplay)
        case failed(message: String)
    }

    enum ApplyStep: String {
        case backingUp
        case removing
        case signalling
    }

    struct Row: Identifiable, Equatable {
        let id: UUID = UUID()
        let remotePath: String
        let filename: String
        let size: Int64
        var shouldRemove: Bool
    }

    struct SummaryDisplay: Equatable {
        let removed: Int
        let skipped: Int
        let failures: [FailureRow]
        /// Set when the user chose the local-zip backup option.
        let backupArchiveURL: URL?
        /// Set when the user chose the server-side backup option.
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
    /// When true, removal backs up jars into
    /// `<root>/backups/moor-plugin-scan-<ts>/` on the server. When false,
    /// downloads + zips them into `~/Downloads/<nick>-plugin-scan-…zip`.
    @Published var serverSideBackup: Bool = true

    // MARK: - Inputs

    let connection: ServerConnection

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let modBackup: ModBackup
    private let advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)?
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        modBackup: ModBackup = ModBackup(),
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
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
    }

    // MARK: - Row toggles

    func toggleRemove(rowID: UUID) {
        guard let idx = rows.firstIndex(where: { $0.id == rowID }) else { return }
        rows[idx].shouldRemove.toggle()
    }

    func selectAll() {
        for idx in rows.indices { rows[idx].shouldRemove = true }
    }

    func deselectAll() {
        for idx in rows.indices { rows[idx].shouldRemove = false }
    }

    // MARK: - Commit

    func commitRemoval() {
        let removeCount = rows.filter(\.shouldRemove).count
        guard removeCount > 0 else { return }
        guard let advisoryRequester else {
            kickOffApply()
            return
        }
        let noun = JarTarget.plugins.nounFor(count: removeCount)
        let request = RestartAdvisory.Request(
            connectionID: connection.id,
            operation: .pluginAddOrRemove,
            title: "Stop the server before continuing",
            changeSummary: ["Remove \(removeCount) \(noun) from plugins/"],
            bodyText: "Removing plugins while the server is running can trigger errors mid-session and may corrupt plugin-managed data. Stop the server in your host panel first, then continue here."
        )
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

    // MARK: - Scan

    private func scan() async {
        phase = .listing
        let rootPath = resolvedMinecraftRootPath()
        let pluginsPath = Self.joining("plugins", under: rootPath)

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
                entries = try await client.listDirectory(at: pluginsPath)
            } catch {
                phase = .listFailed(message: "Could not list \(pluginsPath): \(HumanErrorFormatter.describe(error))")
                return
            }

            let jars = entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".jar") }
            guard !jars.isEmpty else {
                phase = .done(summary: SummaryDisplay(
                    removed: 0, skipped: 0, failures: [],
                    backupArchiveURL: nil, serverBackupPath: nil
                ))
                return
            }
            let sorted = jars.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            rows = sorted.map { entry in
                Row(remotePath: entry.path, filename: entry.name, size: entry.size, shouldRemove: false)
            }
            phase = .results
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    // MARK: - Apply

    /// Removes each selected jar, backing them up first. Shares the
    /// ModBackup + BackupRotation plumbing with the mods flow; different
    /// backup subfolder prefix (`moor-plugin-scan-`) means rotations
    /// don't cross-prune with mod-scan history.
    private func applyChanges() async {
        let toRemove = rows.filter(\.shouldRemove)
        guard !toRemove.isEmpty else {
            phase = .done(summary: SummaryDisplay(
                removed: 0, skipped: rows.count, failures: [],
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

            let backupTargets = toRemove.map {
                ModUpdatePlan.BackupTarget(remotePath: $0.remotePath, filename: $0.filename)
            }
            var failures: [SummaryDisplay.FailureRow] = []
            var backupArchiveURL: URL? = nil
            var serverBackupPath: String? = nil

            if serverSideBackup {
                phase = .applying(step: .backingUp, done: 0, total: backupTargets.count)
                let backupsRoot = Self.joining("backups", under: resolvedMinecraftRootPath())
                let subfolder = ModBackup.suggestedServerBackupSubfolder(kind: JarTarget.plugins.backupKindSuffix)
                do {
                    let result = try await modBackup.moveToServerBackup(
                        targets: backupTargets,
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
                    // Rotate plugin-scan backups independently from
                    // mod-scan backups. BackupRotation's default policy
                    // covers both kinds.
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
                phase = .applying(step: .backingUp, done: 0, total: backupTargets.count)
                let localZipURL = Self.backupDestinationURL(nickname: connection.nickname)
                do {
                    try await modBackup.backup(
                        targets: backupTargets,
                        client: client,
                        destination: localZipURL,
                        onProgress: { [weak self] done, total in
                            Task { @MainActor [weak self] in
                                self?.phase = .applying(step: .backingUp, done: done, total: total)
                            }
                        }
                    )
                    backupArchiveURL = localZipURL
                    phase = .applying(step: .removing, done: 0, total: backupTargets.count)
                    for (idx, target) in backupTargets.enumerated() {
                        if Task.isCancelled { break }
                        do {
                            try await client.remove(at: target.remotePath)
                        } catch {
                            failures.append(SummaryDisplay.FailureRow(
                                path: target.remotePath,
                                reason: HumanErrorFormatter.describe(error)
                            ))
                        }
                        phase = .applying(step: .removing, done: idx + 1, total: backupTargets.count)
                    }
                } catch {
                    failures.append(SummaryDisplay.FailureRow(
                        path: "<backup>",
                        reason: "Local backup failed: \(HumanErrorFormatter.describe(error))"
                    ))
                }
            }

            await client.disconnect()

            phase = .applying(step: .signalling, done: 0, total: 1)
            let pluginsParent = Self.joining("plugins", under: resolvedMinecraftRootPath())
            await domains.signalPathRefresh(connectionID: connection.id, path: pluginsParent)

            let removedCount = toRemove.count - failures.filter { failure in
                toRemove.contains(where: { $0.remotePath == failure.path })
            }.count
            phase = .done(summary: SummaryDisplay(
                removed: removedCount,
                skipped: rows.count - toRemove.count,
                failures: failures,
                backupArchiveURL: backupArchiveURL,
                serverBackupPath: serverBackupPath
            ))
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
        let cleaned = "\(nickname)-plugin-scan-removed-\(stamp)".replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }
}
