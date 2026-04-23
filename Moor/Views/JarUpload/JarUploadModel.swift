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
        var shouldUpload: Bool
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

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let detector: ClientModDetector
    private let jarsDropHandler: JarsDropHandler
    private var activeTask: Task<Void, Never>?
    private var tempRoot: URL?

    init(
        connection: ServerConnection,
        sourceURLs: [URL],
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        detector: ClientModDetector = ClientModDetector(),
        jarsDropHandler: JarsDropHandler = JarsDropHandler()
    ) {
        self.connection = connection
        self.sourceURLs = sourceURLs
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.detector = detector
        self.jarsDropHandler = jarsDropHandler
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
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.upload()
        }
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

        var scanned: [Row] = []
        phase = .scanning(done: 0, total: jarURLs.count, currentFile: nil)
        for (idx, jar) in jarURLs.enumerated() {
            if Task.isCancelled { break }
            phase = .scanning(done: idx, total: jarURLs.count, currentFile: jar.lastPathComponent)
            let classification = await detector.classify(jar: jar, allowNetwork: true)
            let size = (try? FileManager.default.attributesOfItem(atPath: jar.path)[.size] as? Int64) ?? 0
            let defaultUpload: Bool
            switch classification.side {
            case .clientOnly: defaultUpload = !classification.isHighConfidence   // default-skip only when confident
            case .serverSafe: defaultUpload = true
            case .unknown: defaultUpload = true
            }
            scanned.append(Row(
                localURL: jar,
                filename: jar.lastPathComponent,
                size: size,
                classification: classification,
                shouldUpload: defaultUpload
            ))
        }
        rows = scanned
        phase = .results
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
            let modsPath = Self.joining("mods", under: rootPath)
            // Try to ensure mods/ exists; harmless if it already does.
            try? await client.createDirectory(at: modsPath)

            var failures: [SummaryDisplay.FailureRow] = []
            phase = .uploading(done: 0, total: toUpload.count, currentFile: nil)
            for (idx, row) in toUpload.enumerated() {
                if Task.isCancelled { break }
                phase = .uploading(done: idx, total: toUpload.count, currentFile: row.filename)
                let remotePath = Self.joining(row.filename, under: modsPath)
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

            // Refresh Finder for the mods folder so uploads appear without a manual reload.
            await domains.signalPathRefresh(connectionID: connection.id, path: modsPath)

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
