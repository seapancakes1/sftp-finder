import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Audits the mods/ folder of a Minecraft-detected server: lists every jar,
/// downloads each to a local temp dir, classifies via `ClientModDetector`,
/// and lets the user remove the flagged ones (with a backup zip saved to
/// `~/Downloads` first).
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
        case signalling
    }

    struct Row: Identifiable, Equatable {
        let id: UUID = UUID()
        let remotePath: String
        let filename: String
        let size: Int64
        let classification: ClientModClassification
        var shouldRemove: Bool
    }

    struct SummaryDisplay: Equatable {
        let removed: Int
        let skipped: Int
        let failures: [FailureRow]
        let backupArchiveURL: URL?

        struct FailureRow: Equatable, Identifiable {
            let id: UUID = UUID()
            let path: String
            let reason: String
        }
    }

    // MARK: - Published state

    @Published var phase: Phase = .listing
    @Published var rows: [Row] = []

    // MARK: - Inputs

    let connection: ServerConnection

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let detector: ClientModDetector
    private let modBackup: ModBackup
    private var activeTask: Task<Void, Never>?
    private var tempRootURL: URL?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        detector: ClientModDetector = ClientModDetector(),
        modBackup: ModBackup = ModBackup()
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.detector = detector
        self.modBackup = modBackup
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
        rows[idx].shouldRemove.toggle()
    }

    func selectAllFlagged() {
        for idx in rows.indices {
            rows[idx].shouldRemove = (rows[idx].classification.side == .clientOnly)
        }
    }

    func selectConfirmedOnly() {
        for idx in rows.indices {
            let cls = rows[idx].classification
            rows[idx].shouldRemove = (cls.side == .clientOnly && cls.isHighConfidence)
        }
    }

    func deselectAll() {
        for idx in rows.indices { rows[idx].shouldRemove = false }
    }

    // MARK: - Commit

    func commitRemoval() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.applyRemovals()
        }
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
                phase = .done(summary: SummaryDisplay(removed: 0, skipped: 0, failures: [], backupArchiveURL: nil))
                return
            }

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("moor-scan-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            tempRootURL = tempRoot

            var scannedRows: [Row] = []
            phase = .scanning(done: 0, total: jars.count, currentFile: nil)

            for (idx, remote) in jars.enumerated() {
                if Task.isCancelled { break }
                phase = .scanning(done: idx, total: jars.count, currentFile: remote.name)
                let localURL = tempRoot.appendingPathComponent(remote.name)
                do {
                    try await client.downloadFile(at: remote.path, to: localURL)
                    let classification = await detector.classify(jar: localURL, allowNetwork: true)
                    let defaultRemove = classification.side == .clientOnly && classification.isHighConfidence
                    scannedRows.append(Row(
                        remotePath: remote.path,
                        filename: remote.name,
                        size: remote.size,
                        classification: classification,
                        shouldRemove: defaultRemove
                    ))
                } catch {
                    MoorLog.minecraft.info(
                        "Scan: failed to download \(remote.name, privacy: .public) — \(String(describing: error), privacy: .public)"
                    )
                    // Record an "unknown, failed to scan" row so user still sees it.
                    scannedRows.append(Row(
                        remotePath: remote.path,
                        filename: remote.name,
                        size: remote.size,
                        classification: ClientModClassification(side: .unknown, source: .noSignal),
                        shouldRemove: false
                    ))
                }
            }
            rows = scannedRows
            phase = .results
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
    }

    // MARK: - Apply

    private func applyRemovals() async {
        let toRemove = rows.filter(\.shouldRemove)
        guard !toRemove.isEmpty else {
            phase = .done(summary: SummaryDisplay(removed: 0, skipped: rows.count, failures: [], backupArchiveURL: nil))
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

            // 1. Back up every jar we're about to remove.
            phase = .applying(step: .backingUp, done: 0, total: toRemove.count)
            let backupURL = Self.backupDestinationURL(nickname: connection.nickname)
            let targets = toRemove.map {
                ModUpdatePlan.BackupTarget(remotePath: $0.remotePath, filename: $0.filename)
            }
            try await modBackup.backup(
                targets: targets,
                client: client,
                destination: backupURL,
                onProgress: { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        self?.phase = .applying(step: .backingUp, done: done, total: total)
                    }
                }
            )

            // 2. Delete from the server.
            phase = .applying(step: .removing, done: 0, total: toRemove.count)
            var failures: [SummaryDisplay.FailureRow] = []
            for (idx, row) in toRemove.enumerated() {
                if Task.isCancelled { break }
                do {
                    try await client.remove(at: row.remotePath)
                } catch {
                    failures.append(SummaryDisplay.FailureRow(
                        path: row.remotePath,
                        reason: HumanErrorFormatter.describe(error)
                    ))
                }
                phase = .applying(step: .removing, done: idx + 1, total: toRemove.count)
            }

            await client.disconnect()

            // 3. Refresh Finder's view of the mods folder.
            phase = .applying(step: .signalling, done: 0, total: 1)
            let modsParent = Self.joining("mods", under: resolvedMinecraftRootPath())
            await domains.signalPathRefresh(connectionID: connection.id, path: modsParent)

            phase = .done(summary: SummaryDisplay(
                removed: toRemove.count - failures.count,
                skipped: rows.count - toRemove.count,
                failures: failures,
                backupArchiveURL: backupURL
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
