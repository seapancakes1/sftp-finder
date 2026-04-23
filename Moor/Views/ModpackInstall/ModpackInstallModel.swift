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
        let failures: [FailureRow]
        let backupArchiveURL: URL?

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
    @Published var includeOverrides: Bool = true

    // MARK: Inputs

    let connection: ServerConnection
    let mrpackURL: URL

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let installer: ModpackInstaller
    private let reader: MRPackReader
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        mrpackURL: URL,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        installer: ModpackInstaller = ModpackInstaller(),
        reader: MRPackReader = MRPackReader()
    ) {
        self.connection = connection
        self.mrpackURL = mrpackURL
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.installer = installer
        self.reader = reader
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.readAndPlan()
        }
    }

    func confirmInstall() {
        guard case .preview(let index, let fullPlan, _) = phase else { return }
        let selection = selectedPaths
        let filtered = Self.filterPlan(fullPlan, selection: selection)
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.runInstall(index: index, plan: filtered)
        }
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
            return decision.incoming.path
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

        // Default selection: every server-safe mod that isn't already installed.
        // Client-only mods start unchecked; user can force-check to override.
        selectedPaths = Set(plan.decisions.compactMap { decision -> String? in
            guard decision.incoming.shouldInstallOnServer else { return nil }
            if case .alreadyInstalled = decision.classification { return nil }
            return decision.incoming.path
        })
        includeOverrides = overrideCount > 0

        phase = .preview(index: index, plan: plan, overrideCount: overrideCount)
    }

    private func runInstall(index: ModrinthIndex, plan: ModUpdatePlan) async {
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
            let backupDestination: URL? = plan.backupTargets.isEmpty
                ? nil
                : ModBackup.suggestedDestinationURL(nickname: connection.nickname)

            phase = .installing(progress: ModpackInstaller.Progress(
                phase: .preparing, filesDone: 0, filesTotal: 0, currentFile: nil
            ))

            let summary = await installer.install(
                plan: plan,
                includeOverrides: includeOverrides,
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

            await client.disconnect()
            await domains.signalServerRefresh(for: connection.id)

            phase = .done(summary: SummaryDisplay(
                installed: summary.installed,
                updated: summary.updated,
                alreadyInstalled: summary.alreadyInstalled,
                overridesCopied: summary.overridesCopied,
                failures: summary.failures.map {
                    SummaryDisplay.FailureRow(path: $0.path, reason: Self.reasonString(for: $0))
                },
                backupArchiveURL: summary.backupArchiveURL
            ))
        } catch {
            phase = .failed(message: HumanErrorFormatter.describe(error))
        }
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
