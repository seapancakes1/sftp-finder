import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Manages uploading a hand-dropped set of `.jar` files to a Minecraft
/// server's mods folder. Scans each with `ClientModDetector` before upload
/// so the user can drop client-only jars by mistake without them landing on
/// the server.
@MainActor
final class JarUploadModel: ObservableObject {
    enum Phase {
        case expanding
        case expandFailed(message: String)
        case scanning(done: Int, total: Int, currentFile: String?)
        case results
        case uploading(done: Int, total: Int, currentFile: String?)
        case done(summary: SummaryDisplay)
        case failed(message: String)
    }

    struct Row: Identifiable, Equatable {
        let id: UUID = UUID()
        let localURL: URL
        let filename: String
        let size: Int64
        let classification: ClientModClassification
        /// Populated when a Modrinth lookup during classification produced
        /// game_versions/loaders we could compare to the server's
        /// detection. Nil = no version verdict (unknown to Modrinth or
        /// server version missing).
        let versionConflict: VersionConflict?
        var shouldUpload: Bool
        /// Captured at scan time: was this row auto-defaulted to upload?
        /// Drives the "relevant rows first" sort — auto-upload rows stay
        /// at the top regardless of later toggle edits, so the list
        /// doesn't shuffle while the user works.
        let autoCheckedAtScan: Bool
    }

    struct SummaryDisplay: Equatable {
        let uploaded: Int
        let skipped: Int
        let failures: [FailureRow]

        struct FailureRow: Equatable, Identifiable {
            let id: UUID = UUID()
            let filename: String
            let reason: String
        }
    }

    // MARK: - Published

    @Published var phase: Phase = .expanding
    @Published var rows: [Row] = []

    // MARK: - Inputs

    let connection: ServerConnection
    let sourceURLs: [URL]
    /// Which server folder to upload into. `.mods` runs the full
    /// client-only classification pipeline from M4; `.plugins` skips it
    /// (plugins are server-side by definition) and passes each row
    /// through as `.serverSafe`.
    let target: JarTarget

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let detector: ClientModDetector
    private let jarsDropHandler: JarsDropHandler
    /// Same advisory plumbing as the scan/modpack flows: VM injects a
    /// closure that raises the shared restart-advisory sheet before
    /// upload bytes actually move.
    private let advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)?
    private var activeTask: Task<Void, Never>?
    private var tempRoot: URL?

    init(
        connection: ServerConnection,
        sourceURLs: [URL],
        target: JarTarget = .mods,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        detector: ClientModDetector = ClientModDetector(),
        jarsDropHandler: JarsDropHandler = JarsDropHandler(),
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.connection = connection
        self.sourceURLs = sourceURLs
        self.target = target
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.detector = detector
        self.jarsDropHandler = jarsDropHandler
        self.advisoryRequester = advisoryRequester
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.expandAndScan()
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
        cleanupTempRoot()
    }

    // MARK: - Row toggles

    func toggleUpload(rowID: UUID) {
        guard let idx = rows.firstIndex(where: { $0.id == rowID }) else { return }
        rows[idx].shouldUpload.toggle()
    }

    func selectAllSafe() {
        for idx in rows.indices {
            rows[idx].shouldUpload = (rows[idx].classification.side != .clientOnly)
        }
    }

    func selectAll() {
        for idx in rows.indices { rows[idx].shouldUpload = true }
    }

    func deselectAll() {
        for idx in rows.indices { rows[idx].shouldUpload = false }
    }

    // MARK: - Commit

    func commitUpload() {
        let uploadCount = rows.filter(\.shouldUpload).count
        guard uploadCount > 0 else { return }
        let kickoff: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.activeTask?.cancel()
            self.activeTask = Task { [weak self] in
                await self?.upload()
            }
        }
        guard let advisoryRequester else {
            kickoff()
            return
        }
        let operation: RestartAdvisory.OperationKind =
            target == .plugins ? .pluginAddOrRemove : .modAdd
        let noun = target.nounFor(count: uploadCount)
        let request = RestartAdvisory.Request(
            connectionID: connection.id,
            operation: operation,
            title: "Stop the server before continuing",
            changeSummary: ["Add \(uploadCount) \(noun) to \(target.folderName)/"],
            bodyText: "Adding jars while the server is running can cause the server to pick them up mid-session in ways the author didn't expect. Stop the server in your host panel first, then continue here."
        )
        advisoryRequester(request, kickoff)
    }

    // MARK: - Expand + scan

    private func expandAndScan() async {
        phase = .expanding
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("moor-jarupload-\(UUID().uuidString)", isDirectory: true)
        self.tempRoot = tempRoot

        let jarURLs: [URL]
        do {
            jarURLs = try jarsDropHandler.expandToJarURLs(sources: sourceURLs, tempRoot: tempRoot)
        } catch {
            phase = .expandFailed(message: HumanErrorFormatter.describe(error))
            return
        }

        guard !jarURLs.isEmpty else {
            phase = .expandFailed(message: "No .jar files found in the drop.")
            return
        }

        // Pull the cached Minecraft detection once so each row can run the
        // CompatibilityChecker using it. Missing detection → no version
        // pills fire.
        let serverDetection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )

        var scanned: [Row] = []
        phase = .scanning(done: 0, total: jarURLs.count, currentFile: nil)
        for (idx, jar) in jarURLs.enumerated() {
            if Task.isCancelled { break }
            phase = .scanning(done: idx, total: jarURLs.count, currentFile: jar.lastPathComponent)
            let classification: ClientModClassification
            let versionConflict: VersionConflict?
            let defaultUpload: Bool
            if target == .plugins {
                // Plugins are always server-side — skip the classifier +
                // Modrinth pipeline entirely. All rows default to upload;
                // no client-only flag, no version pill.
                classification = ClientModClassification(side: .serverSafe, source: .noSignal)
                versionConflict = nil
                defaultUpload = true
            } else {
                classification = await detector.classify(jar: jar, allowNetwork: true)
                switch classification.side {
                case .clientOnly: defaultUpload = !classification.isHighConfidence   // default-skip only when confident
                case .serverSafe: defaultUpload = true
                case .unknown: defaultUpload = true
                }
                versionConflict = Self.computeVersionConflict(
                    classification: classification,
                    serverDetection: serverDetection
                )
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: jar.path)[.size] as? Int64) ?? 0
            scanned.append(Row(
                localURL: jar,
                filename: jar.lastPathComponent,
                size: size,
                classification: classification,
                versionConflict: versionConflict,
                shouldUpload: defaultUpload,
                autoCheckedAtScan: defaultUpload
            ))
        }
        // Auto-upload rows bubble to the top so the user's eye lands on
        // what's pre-selected; others (client-only jars defaulting to
        // skip) sit below in alphabetical order. Position is snapshotted
        // so subsequent toggle edits don't re-shuffle.
        scanned.sort { lhs, rhs in
            if lhs.autoCheckedAtScan != rhs.autoCheckedAtScan {
                return lhs.autoCheckedAtScan
            }
            return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }
        rows = scanned
        phase = .results
    }

    /// Reuses the `ProjectSummary` embedded in `ClientModClassification.Source.modrinthAPI`
    /// if present. For any other source, returns nil — we have no authoritative
    /// version info to check against.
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

    // MARK: - Upload

    private func upload() async {
        let toUpload = rows.filter(\.shouldUpload)
        guard !toUpload.isEmpty else {
            phase = .done(summary: SummaryDisplay(uploaded: 0, skipped: rows.count, failures: []))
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

            let rootPath = resolvedMinecraftRootPath()
            let targetPath = Self.joining(target.folderName, under: rootPath)
            // Try to ensure the target folder exists; harmless if it
            // already does. On a pure Paper server uploading mods, this
            // would materialize a mods/ dir; we rely on the drop router
            // to pick the right target so this mkdir is usually a no-op.
            try? await client.createDirectory(at: targetPath)

            var failures: [SummaryDisplay.FailureRow] = []
            phase = .uploading(done: 0, total: toUpload.count, currentFile: nil)
            for (idx, row) in toUpload.enumerated() {
                if Task.isCancelled { break }
                phase = .uploading(done: idx, total: toUpload.count, currentFile: row.filename)
                let remotePath = Self.joining(row.filename, under: targetPath)
                do {
                    try await client.uploadFile(at: row.localURL, to: remotePath)
                } catch {
                    failures.append(.init(
                        filename: row.filename,
                        reason: HumanErrorFormatter.describe(error)
                    ))
                }
            }
            await client.disconnect()

            // Refresh Finder for the target folder so uploads appear without a manual reload.
            await domains.signalPathRefresh(connectionID: connection.id, path: targetPath)

            phase = .done(summary: SummaryDisplay(
                uploaded: toUpload.count - failures.count,
                skipped: rows.count - toUpload.count,
                failures: failures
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
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        tempRoot = nil
    }

    static func joining(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
