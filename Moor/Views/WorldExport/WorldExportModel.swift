import Foundation
import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft

/// Drives the `Export World` sheet. Two possible destinations — a
/// server-side backup directory (non-destructive copy) or a local `.zip`
/// download. The user picks on the `.choosing` screen; phase then
/// advances through `.running` → `.done` / `.failed`.
@MainActor
final class WorldExportModel: ObservableObject {
    enum Destination: String, CaseIterable, Identifiable, Equatable {
        case serverBackup
        case localZip
        var id: String { rawValue }
    }

    enum Phase: Equatable {
        case choosing
        case running(
            destination: Destination,
            phase: WorldExporter.Progress.Phase,
            folder: String?,
            filesDone: Int,
            filesTotal: Int
        )
        case done(Summary)
        case failed(String)
    }

    struct Summary: Equatable {
        let destination: Destination
        let filesProcessed: Int
        let totalBytes: Int64
        /// Server path when `destination == .serverBackup`; else `nil`.
        let serverPath: String?
        /// Local zip URL when `destination == .localZip`; else `nil`.
        let zipURL: URL?
    }

    @Published var phase: Phase = .choosing

    let connection: ServerConnection
    /// World folders detected on this server, in MC's canonical order
    /// (`world`, `world_nether`, `world_the_end`). Sheet shows the set
    /// so the user knows what's about to ship.
    let worldFolders: [MinecraftDetection.MinecraftFolder]
    let rootPath: String

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let exporter: WorldExporter
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        detection: MinecraftDetection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        exporter: WorldExporter = WorldExporter()
    ) {
        self.connection = connection
        self.rootPath = detection.rootPath
        self.worldFolders = Self.worldFolders(in: detection)
        self.vault = vault
        self.knownHosts = knownHosts
        self.exporter = exporter
    }

    /// Total human label for the detected worlds, e.g. "world, world_nether".
    var folderListDisplay: String {
        worldFolders.map(\.rawValue).joined(separator: ", ")
    }

    func start(destination: Destination) {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.run(destination: destination)
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    /// True when the operation can be cancelled (anything other than a
    /// terminal state or the initial picker).
    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    private func run(destination: Destination) async {
        do {
            let folders = worldFolders.map(\.rawValue)
            guard !folders.isEmpty else {
                phase = .failed("No world folders detected on this server.")
                return
            }

            let exporterDestination: WorldExporter.Destination
            switch destination {
            case .serverBackup:
                exporterDestination = .serverBackup
            case .localZip:
                exporterDestination = .localZip(
                    WorldExporter.suggestedZipURL(nickname: connection.nickname)
                )
            }

            phase = .running(
                destination: destination,
                phase: .scanning,
                folder: nil,
                filesDone: 0,
                filesTotal: 0
            )

            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let result = try await exporter.export(
                folders: folders,
                rootPath: rootPath,
                nickname: connection.nickname,
                destination: exporterDestination,
                client: client,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.applyProgress(progress, destination: destination)
                    }
                }
            )

            if let serverPath = result.serverBackupPath {
                // The backup went straight to the server; have Finder list
                // the new folder (and `backups/` itself, if it was created).
                let backups = RemotePath.parent(of: serverPath)
                await DomainManager().signalPathsRefresh(
                    connectionID: connection.id,
                    paths: [backups, RemotePath.parent(of: backups)]
                )
            }

            try Task.checkCancellation()

            phase = .done(Summary(
                destination: destination,
                filesProcessed: result.filesProcessed,
                totalBytes: result.totalBytes,
                serverPath: result.serverBackupPath,
                zipURL: result.zipURL
            ))
        } catch is CancellationError {
            phase = .failed("Export cancelled.")
        } catch {
            phase = .failed(HumanErrorFormatter.describe(error))
        }
    }

    private func applyProgress(
        _ progress: WorldExporter.Progress,
        destination: Destination
    ) {
        // Don't clobber a terminal state with a late progress tick.
        if case .done = phase { return }
        if case .failed = phase { return }
        phase = .running(
            destination: destination,
            phase: progress.phase,
            folder: progress.folder,
            filesDone: progress.filesDone,
            filesTotal: progress.filesTotal
        )
    }

    /// Opens the zip / backup folder in Finder. Called from the done
    /// view's "Show in Finder" button.
    func revealInFinder() {
        guard case .done(let summary) = phase else { return }
        if let zipURL = summary.zipURL {
            NSWorkspace.shared.activateFileViewerSelecting([zipURL])
        }
        // Server-side backup lives remotely; Finder integration would
        // require mounting the File Provider domain, which isn't always
        // set up — keep it best-effort and only act on the local path.
    }

    // MARK: - Folder selection

    /// Canonical MC-world order so the UI doesn't shuffle rows.
    private static func worldFolders(in detection: MinecraftDetection) -> [MinecraftDetection.MinecraftFolder] {
        let canonical: [MinecraftDetection.MinecraftFolder] = [.world, .worldNether, .worldTheEnd]
        return canonical.filter { detection.existingFolders.contains($0) }
    }
}
