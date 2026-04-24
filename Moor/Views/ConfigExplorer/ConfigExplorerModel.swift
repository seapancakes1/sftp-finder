import Foundation
import SwiftUI
import MoorCore
import MoorMinecraft

/// Drives the Config Explorer sheet: discovers configs on the server,
/// loads each selected file's bytes, parses them via the format-specific
/// parser, accumulates user edits in an in-memory dict, and saves with
/// restart-advisory + server-side backup + rotation.
///
/// Phase progression: `.loadingTree → .browsing` → user picks a file →
/// `.loadingFile → .browsing` (with `openFile` set) → user edits → Save
/// → `.saving → .browsing` (reloaded file) or `.saveFailed`.
@MainActor
final class ConfigExplorerModel: ObservableObject {
    enum Phase: Equatable {
        case loadingTree
        case loadFailed(message: String)
        case browsing
        case loadingFile(path: String)
        case saving(step: SaveStep)
        case saveFailed(message: String)
    }

    enum SaveStep: String {
        case backingUp
        case uploading
        case rotating
        case refreshing
    }

    // MARK: - Published state

    @Published var phase: Phase = .loadingTree
    @Published var tree: ConfigTree = ConfigTree(serverFiles: [], plugins: [], modConfigs: [])
    /// File currently open in the right pane, if any. Set when the user
    /// picks a file from the tree; cleared when the sheet closes.
    @Published var openFile: ConfigFile?
    /// Populated alongside `openFile` when the file's basename matches
    /// a Minecraft user-list format (ops.json, whitelist.json, etc.).
    /// The sheet renders `PlayerListEditor` instead of the generic
    /// structured editor when this is non-nil. Raw-text mode still
    /// available via the segmented picker for power users.
    @Published var openPlayerList: PlayerListFile?
    /// Key path → new value for edits staged in memory. Save flushes this
    /// to the server and clears on success. Keyed first by file path,
    /// then by `displayKey`.
    @Published var pendingEdits: [String: [String: ConfigValue]] = [:]
    /// Most recent save result, shown in a banner above the tree.
    @Published var lastSaveSummary: SaveSummary?

    struct SaveSummary: Equatable {
        let fileCount: Int
        let backupPath: String?
        let failures: [Failure]
        struct Failure: Equatable, Identifiable {
            let id: UUID = UUID()
            let path: String
            let reason: String
        }
    }

    // MARK: - Inputs

    let connection: ServerConnection

    // MARK: - Dependencies

    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let domains: DomainManager
    private let discoverer: ConfigDiscoverer
    private let configBackup: ConfigBackup
    private let advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)?
    private var activeTask: Task<Void, Never>?

    init(
        connection: ServerConnection,
        vault: CredentialVault,
        knownHosts: KnownHostStore,
        domains: DomainManager,
        discoverer: ConfigDiscoverer = ConfigDiscoverer(),
        configBackup: ConfigBackup = ConfigBackup(),
        advisoryRequester: ((RestartAdvisory.Request, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.connection = connection
        self.vault = vault
        self.knownHosts = knownHosts
        self.domains = domains
        self.discoverer = discoverer
        self.configBackup = configBackup
        self.advisoryRequester = advisoryRequester
    }

    // MARK: - Lifecycle

    func start() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.loadTree()
        }
    }

    func cancelActive() {
        activeTask?.cancel()
        activeTask = nil
    }

    // MARK: - Tree load

    private func loadTree() async {
        phase = .loadingTree
        let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        guard let detection else {
            phase = .loadFailed(message: "No Minecraft detection on this connection. Run Test Connection to re-detect.")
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
            defer { Task { await client.disconnect() } }
            let tree = await discoverer.discover(
                rootPath: detection.rootPath,
                existingFolders: detection.existingFolders,
                client: client
            )
            self.tree = tree
            self.phase = .browsing
        } catch {
            phase = .loadFailed(message: HumanErrorFormatter.describe(error))
        }
    }

    // MARK: - File open

    func openFile(_ ref: ConfigFileRef) {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.loadFile(ref)
        }
    }

    private func loadFile(_ ref: ConfigFileRef) async {
        phase = .loadingFile(path: ref.path)
        do {
            let credentials = try vault.resolve(for: connection)
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }

            // Stream the file into memory via readChunks. Config files
            // are tiny (< 100 KB in practice); cap at 1 MB so a mis-
            // extensioned binary doesn't blow up the buffer.
            var accumulated = Data()
            accumulated.reserveCapacity(16 * 1024)
            let stream = client.readChunks(at: ref.path, chunkSize: 64 * 1024)
            for try await chunk in stream {
                accumulated.append(chunk)
                if accumulated.count > 1_048_576 {
                    phase = .loadFailed(message: "This file is larger than 1 MB. Open it in Finder to edit.")
                    return
                }
            }
            let text = String(data: accumulated, encoding: .utf8) ?? ""
            let parsed = parse(path: ref.path, text: text, format: ref.format)
            self.openFile = parsed
            // If this is a Minecraft user-list file, also decode it as
            // a PlayerListFile so the sheet can render the specialized
            // editor. Failures (malformed JSON, not an array) leave
            // the player-list nil — the sheet falls back to raw-text.
            if let playerFormat = PlayerListFormat.forFilename(ref.name) {
                self.openPlayerList = try? PlayerListFile.parse(format: playerFormat, text: text)
            } else {
                self.openPlayerList = nil
            }
            self.phase = .browsing
        } catch {
            phase = .loadFailed(message: HumanErrorFormatter.describe(error))
        }
    }

    private func parse(path: String, text: String, format: ConfigFormat) -> ConfigFile {
        switch format {
        case .javaProperties: return JavaPropertiesParser.parse(path: path, text: text)
        case .toml: return TOMLParser.parse(path: path, text: text)
        case .yaml: return YAMLParser.parse(path: path, text: text)
        case .json, .json5: return JSONParser.parse(path: path, text: text, format: format)
        case .unknown:
            return ConfigFile(path: path, format: .unknown, entries: [], rawText: text)
        }
    }

    // MARK: - Edits

    /// Records a pending edit for a specific key in the currently-open
    /// file. The UI observes `pendingEdits[path]` to surface "unsaved
    /// changes" + power the Save button's enabled state.
    func stageEdit(filePath: String, displayKey: String, value: ConfigValue) {
        var forFile = pendingEdits[filePath] ?? [:]
        forFile[displayKey] = value
        pendingEdits[filePath] = forFile
    }

    /// Drops one edit. Empty → removes the whole file's entry so
    /// `hasPendingEdits` reads false.
    func clearEdit(filePath: String, displayKey: String) {
        guard var forFile = pendingEdits[filePath] else { return }
        forFile.removeValue(forKey: displayKey)
        if forFile.isEmpty {
            pendingEdits.removeValue(forKey: filePath)
        } else {
            pendingEdits[filePath] = forFile
        }
    }

    var hasPendingEdits: Bool {
        pendingEdits.values.contains { !$0.isEmpty }
    }

    /// Convenience for the sheet: did the user stage any raw-text
    /// override for the currently-open file? Raw-text saves use a
    /// dedicated pseudo-key so they don't collide with structured edits.
    static let rawTextPseudoKey = "__moor_raw_text__"

    func stageRawText(filePath: String, newText: String) {
        stageEdit(filePath: filePath, displayKey: Self.rawTextPseudoKey, value: .string(newText))
    }

    // MARK: - Save

    func commitSave() {
        guard hasPendingEdits else { return }
        guard let advisoryRequester else {
            kickOffSave()
            return
        }
        let request = buildAdvisoryRequest()
        advisoryRequester(request) { [weak self] in
            self?.kickOffSave()
        }
    }

    private func buildAdvisoryRequest() -> RestartAdvisory.Request {
        var summary: [String] = []
        var requiresRestart = false
        for (path, edits) in pendingEdits {
            let filename = (path as NSString).lastPathComponent
            let count = edits.count
            summary.append("Update \(count) key\(count == 1 ? "" : "s") in \(filename)")
            if ConfigCatalog.shared.requiresRestart(filename: filename, updatedKeys: Array(edits.keys)) {
                requiresRestart = true
            }
        }
        let body = requiresRestart
            ? "Some of these changes only take effect after the server restarts. Stop the server in your host panel first, then continue here."
            : "These changes might take effect immediately, but some plugin/mod config reloads require a full server restart. When in doubt, stop the server first."
        return RestartAdvisory.Request(
            connectionID: connection.id,
            operation: .configSave,
            title: requiresRestart ? "Stop the server before saving" : "Review config changes",
            changeSummary: summary,
            bodyText: body
        )
    }

    private func kickOffSave() {
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            await self?.performSave()
        }
    }

    private func performSave() async {
        let editsSnapshot = pendingEdits
        guard !editsSnapshot.isEmpty else { return }
        let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        )
        guard let detection else {
            phase = .saveFailed(message: "Moor can't find your Minecraft server right now, so it can't save a backup. Try reconnecting and saving again.")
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

            // Backup every file we're about to touch. Failures aren't
            // fatal — log + keep going so a save isn't blocked by a
            // permission hiccup on the backup dir.
            phase = .saving(step: .backingUp)
            let paths = Array(editsSnapshot.keys)
            var backupPath: String?
            do {
                let result = try await configBackup.backupFiles(
                    paths,
                    client: client,
                    rootPath: detection.rootPath
                )
                backupPath = result.directoryPath
            } catch {
                MoorLog.minecraft.error(
                    "ConfigBackup failed: \(String(describing: error), privacy: .public)"
                )
            }

            // Upload each edited file's new bytes.
            phase = .saving(step: .uploading)
            var failures: [SaveSummary.Failure] = []
            let fm = FileManager.default
            let tmpRoot = fm.temporaryDirectory.appendingPathComponent(
                "moor-configsave-\(UUID().uuidString)",
                isDirectory: true
            )
            try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmpRoot) }

            for (path, edits) in editsSnapshot {
                do {
                    let format = ConfigFormat.forFilename((path as NSString).lastPathComponent)
                    let newText: String
                    if let rawOverride = edits[Self.rawTextPseudoKey],
                       case .string(let rawText) = rawOverride {
                        newText = rawText
                    } else {
                        // Re-parse the current file (fresh from disk)
                        // so serializer sees the actual source bytes,
                        // not a cached `openFile.rawText` that might be
                        // stale relative to the server.
                        let current = try await fetchText(at: path, client: client)
                        let parsed = parse(path: path, text: current, format: format)
                        newText = serialize(file: parsed, updatedValues: edits)
                    }
                    let localURL = tmpRoot.appendingPathComponent(UUID().uuidString)
                    try newText.data(using: .utf8)?.write(to: localURL)
                    try await client.uploadFile(at: localURL, to: path)
                } catch {
                    failures.append(SaveSummary.Failure(
                        path: path,
                        reason: HumanErrorFormatter.describe(error)
                    ))
                }
            }

            // Rotate config backups — best-effort cleanup.
            phase = .saving(step: .rotating)
            let backupsRoot = Self.join("backups", under: detection.rootPath)
            _ = await BackupRotation().apply(
                rootBackupsPath: backupsRoot,
                client: client
            )

            await client.disconnect()

            // Refresh Finder for each parent directory we wrote into.
            phase = .saving(step: .refreshing)
            let parents = Set(editsSnapshot.keys.map {
                ($0 as NSString).deletingLastPathComponent
            })
            await domains.signalPathsRefresh(
                connectionID: connection.id,
                paths: parents
            )

            lastSaveSummary = SaveSummary(
                fileCount: editsSnapshot.count - failures.count,
                backupPath: backupPath,
                failures: failures
            )
            pendingEdits.removeAll()
            openFile = nil
            phase = .browsing
            // Re-walk the tree — sizes / timestamps changed.
            activeTask = Task { [weak self] in
                await self?.loadTree()
            }
        } catch {
            phase = .saveFailed(message: HumanErrorFormatter.describe(error))
        }
    }

    private func serialize(file: ConfigFile, updatedValues: [String: ConfigValue]) -> String {
        // Strip the raw-text pseudo-key; serializers don't need it.
        var filtered = updatedValues
        filtered.removeValue(forKey: Self.rawTextPseudoKey)
        switch file.format {
        case .javaProperties:
            return JavaPropertiesParser.serialize(original: file, updatedValues: filtered)
        case .toml:
            return TOMLParser.serialize(original: file, updatedValues: filtered)
        case .yaml:
            return YAMLParser.serialize(original: file, updatedValues: filtered)
        case .json, .json5:
            return JSONParser.serialize(original: file, updatedValues: filtered)
        case .unknown:
            return file.rawText
        }
    }

    private func fetchText(at path: String, client: any RemoteFileClient) async throws -> String {
        var buf = Data()
        let stream = client.readChunks(at: path, chunkSize: 64 * 1024)
        for try await chunk in stream {
            buf.append(chunk)
            if buf.count > 1_048_576 { break }
        }
        return String(data: buf, encoding: .utf8) ?? ""
    }

    // MARK: - Utility

    private static func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
