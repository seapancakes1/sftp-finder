import Foundation
import MoorCore

/// Abstraction over URL-based file downloading so tests can stub the network.
public protocol FileDownloading: Sendable {
    /// Downloads `url` to a caller-owned temporary file. Caller must delete
    /// the returned file when done. Throws on network error or non-2xx HTTP.
    func download(_ url: URL) async throws -> URL
}

/// Default `URLSession`-backed implementation. Honors the host's redirects.
public struct URLSessionDownloader: FileDownloading {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func download(_ url: URL) async throws -> URL {
        let (tempURL, response) = try await session.download(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(URLError.Code(rawValue: http.statusCode))
        }
        // Move out of URLSession's temp location (which disappears quickly).
        let stable = FileManager.default.temporaryDirectory
            .appendingPathComponent("moor-download-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: tempURL, to: stable)
        return stable
    }
}

/// Orchestrates the end-to-end `.mrpack` → server install. Mod files are
/// downloaded from their Modrinth CDN URLs, SHA512-verified, and uploaded
/// via the injected `RemoteFileClient`. Overrides are extracted from the
/// `.mrpack` zip and uploaded after mods, with `server-overrides/` layered
/// on top of `overrides/` per spec.
///
/// M3-plus: install is **update-aware**. Callers pass in a
/// `ModUpdatePlan` computed from the pre-listed server mods folder — the
/// installer backs up any "about to be replaced" jars to a local zip (via
/// `ModBackup`) and removes them from the server before uploading the new
/// versions. "Already installed" decisions are reported in the summary but
/// do no I/O.
public actor ModpackInstaller {
    public struct Progress: Sendable {
        public enum Phase: String, Sendable {
            case preparing
            case backingUp
            case removingOldVersions
            case downloading
            case applyingOverrides
            case done
        }
        public let phase: Phase
        public let filesDone: Int
        public let filesTotal: Int
        public let currentFile: String?

        public init(phase: Phase, filesDone: Int, filesTotal: Int, currentFile: String?) {
            self.phase = phase
            self.filesDone = filesDone
            self.filesTotal = filesTotal
            self.currentFile = currentFile
        }
    }

    public struct Outcome: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let path: String
        public let status: Status

        public enum Status: Sendable, Equatable {
            case installed
            case updated(oldFilename: String)
            case alreadyInstalled
            case failed(reason: String)
        }

        public init(path: String, status: Status, id: UUID = UUID()) {
            self.id = id
            self.path = path
            self.status = status
        }
    }

    public struct Summary: Sendable {
        public let installed: Int
        public let updated: Int
        public let alreadyInstalled: Int
        public let overridesCopied: Int
        public let outcomes: [Outcome]
        /// Path to the zip of replaced jars, if any were backed up.
        public let backupArchiveURL: URL?
        /// Absolute remote paths of directories the installer wrote to (either
        /// by uploading a file into, removing a file from, or creating an
        /// intermediate directory). Callers that host a File Provider view
        /// should signal re-enumeration for each of these so Finder sees the
        /// changes without a manual refresh.
        public let touchedParentPaths: Set<String>

        public var failures: [Outcome] {
            outcomes.filter {
                if case .failed = $0.status { return true }
                return false
            }
        }
    }

    private let downloader: any FileDownloading
    private let reader: MRPackReader
    private let modBackup: ModBackup

    public init(
        downloader: any FileDownloading = URLSessionDownloader(),
        reader: MRPackReader = MRPackReader(),
        modBackup: ModBackup = ModBackup()
    ) {
        self.downloader = downloader
        self.reader = reader
        self.modBackup = modBackup
    }

    public func install(
        plan: ModUpdatePlan,
        includeOverrides: Bool,
        mrpackURL: URL,
        client: any RemoteFileClient,
        rootPath: String,
        concurrency: Int = 4,
        backupDestination: URL?,
        progress: @Sendable @escaping (Progress) -> Void
    ) async -> Summary {
        progress(Progress(phase: .preparing, filesDone: 0, filesTotal: 0, currentFile: nil))

        var outcomes: [Outcome] = []
        var backupArchiveURL: URL? = nil
        var touchedParents: Set<String> = []

        // 1. Back up any jars that will be replaced. If the user asked for a
        // backup destination and there are targets, we do this first — a
        // failed backup aborts the whole install so the user never loses old
        // jars to a partial update.
        if let backupDestination, !plan.backupTargets.isEmpty {
            progress(Progress(
                phase: .backingUp,
                filesDone: 0,
                filesTotal: plan.backupTargets.count,
                currentFile: nil
            ))
            do {
                try await modBackup.backup(
                    targets: plan.backupTargets,
                    client: client,
                    destination: backupDestination,
                    onProgress: { done, total in
                        progress(Progress(
                            phase: .backingUp,
                            filesDone: done,
                            filesTotal: total,
                            currentFile: nil
                        ))
                    }
                )
                backupArchiveURL = backupDestination
            } catch {
                outcomes.append(Outcome(
                    path: "<backup>",
                    status: .failed(reason: "Backup failed: \(error). Install aborted.")
                ))
                progress(Progress(phase: .done, filesDone: 0, filesTotal: 0, currentFile: nil))
                return makeSummary(
                    outcomes: outcomes,
                    overridesCopied: 0,
                    backupArchiveURL: nil,
                    touchedParentPaths: touchedParents
                )
            }
        }

        // 2. Remove old-version jars from the server. Only runs after a
        // successful backup (or if no targets existed).
        if !plan.backupTargets.isEmpty {
            progress(Progress(
                phase: .removingOldVersions,
                filesDone: 0,
                filesTotal: plan.backupTargets.count,
                currentFile: nil
            ))
            for (idx, target) in plan.backupTargets.enumerated() {
                if Task.isCancelled { break }
                do {
                    try await client.remove(at: target.remotePath)
                    let parent = RemotePath.parent(of: target.remotePath)
                    for ancestor in Self.ancestorsUpTo(rootPath: rootPath, from: parent) {
                        touchedParents.insert(ancestor)
                    }
                } catch {
                    outcomes.append(Outcome(
                        path: target.remotePath,
                        status: .failed(reason: "Couldn't remove old version: \(error)")
                    ))
                }
                progress(Progress(
                    phase: .removingOldVersions,
                    filesDone: idx + 1,
                    filesTotal: plan.backupTargets.count,
                    currentFile: target.filename
                ))
            }
        }

        // 3. Record skip decisions up front so they show in the summary.
        for decision in plan.filesToSkip {
            outcomes.append(Outcome(
                path: decision.incoming.path,
                status: .alreadyInstalled
            ))
        }

        // 4. Download + verify + upload the files the plan says to install.
        let toInstall = plan.filesToUpload
        progress(Progress(
            phase: .downloading,
            filesDone: 0,
            filesTotal: toInstall.count,
            currentFile: nil
        ))

        var done = 0
        await withTaskGroup(of: InstallFileResult.self) { group in
            let limit = max(1, min(concurrency, toInstall.count))
            var iterator = toInstall.makeIterator()
            for _ in 0..<limit {
                if let next = iterator.next() {
                    group.addTask { [downloader, self] in
                        await self.installFile(next, client: client, rootPath: rootPath, downloader: downloader)
                    }
                }
            }
            while let result = await group.next() {
                outcomes.append(result.outcome)
                if let parent = result.writtenParent {
                    for ancestor in Self.ancestorsUpTo(rootPath: rootPath, from: parent) {
                        touchedParents.insert(ancestor)
                    }
                }
                done += 1
                progress(Progress(
                    phase: .downloading,
                    filesDone: done,
                    filesTotal: toInstall.count,
                    currentFile: result.outcome.path
                ))
                if let next = iterator.next() {
                    group.addTask { [downloader, self] in
                        await self.installFile(next, client: client, rootPath: rootPath, downloader: downloader)
                    }
                }
            }
        }

        // 5. Overrides. Optional per user's checkbox. Apply `overrides/` first,
        // then `server-overrides/` (overwrites). Within each, path order for
        // reproducibility.
        var overridesCopied = 0
        if includeOverrides {
            let overrideEntries: [MRPackReader.OverrideEntry]
            do {
                overrideEntries = try reader.listOverrides(from: mrpackURL)
            } catch {
                outcomes.append(Outcome(
                    path: "<overrides>",
                    status: .failed(reason: "Could not list overrides: \(error)")
                ))
                progress(Progress(phase: .done, filesDone: done, filesTotal: toInstall.count, currentFile: nil))
                return makeSummary(
                    outcomes: outcomes,
                    overridesCopied: 0,
                    backupArchiveURL: backupArchiveURL,
                    touchedParentPaths: touchedParents
                )
            }

            let sortedOverrides = overrideEntries.sorted { a, b in
                if a.kind == b.kind { return a.relativePath < b.relativePath }
                return a.kind == .overrides
            }

            progress(Progress(
                phase: .applyingOverrides,
                filesDone: 0,
                filesTotal: sortedOverrides.count,
                currentFile: nil
            ))

            for (idx, entry) in sortedOverrides.enumerated() {
                if Task.isCancelled {
                    outcomes.append(Outcome(path: entry.relativePath, status: .failed(reason: "Cancelled")))
                    continue
                }
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("moor-override-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: temp) }
                do {
                    try reader.extract(entry, from: mrpackURL, to: temp)
                    let remotePath = Self.joining(entry.relativePath, under: rootPath)
                    try await Self.ensureParentDirectories(for: remotePath, client: client)
                    try await client.uploadFile(at: temp, to: remotePath)
                    let parent = RemotePath.parent(of: remotePath)
                    for ancestor in Self.ancestorsUpTo(rootPath: rootPath, from: parent) {
                        touchedParents.insert(ancestor)
                    }
                    overridesCopied += 1
                } catch {
                    outcomes.append(Outcome(
                        path: entry.relativePath,
                        status: .failed(reason: "override: \(error)")
                    ))
                }
                progress(Progress(
                    phase: .applyingOverrides,
                    filesDone: idx + 1,
                    filesTotal: sortedOverrides.count,
                    currentFile: entry.relativePath
                ))
            }
        }

        progress(Progress(phase: .done, filesDone: done, filesTotal: toInstall.count, currentFile: nil))
        return makeSummary(
            outcomes: outcomes,
            overridesCopied: overridesCopied,
            backupArchiveURL: backupArchiveURL,
            touchedParentPaths: touchedParents
        )
    }

    // MARK: - Per-file pipeline

    /// Return value for `installFile`. Carries the user-visible outcome plus
    /// the remote parent directory that was written to (nil when the file
    /// didn't make it onto the server, so callers don't signal a stale
    /// refresh for directories we never touched).
    private struct InstallFileResult: Sendable {
        let outcome: Outcome
        let writtenParent: String?
    }

    private func installFile(
        _ decision: ModUpdateDecision,
        client: any RemoteFileClient,
        rootPath: String,
        downloader: any FileDownloading
    ) async -> InstallFileResult {
        let file = decision.incoming
        guard let downloadURL = file.downloads.first else {
            return InstallFileResult(
                outcome: Outcome(path: file.path, status: .failed(reason: "Empty downloads[] in index")),
                writtenParent: nil
            )
        }
        if Task.isCancelled {
            return InstallFileResult(
                outcome: Outcome(path: file.path, status: .failed(reason: "Cancelled")),
                writtenParent: nil
            )
        }
        do {
            let localURL = try await downloader.download(downloadURL)
            defer { try? FileManager.default.removeItem(at: localURL) }
            if Task.isCancelled {
                return InstallFileResult(
                    outcome: Outcome(path: file.path, status: .failed(reason: "Cancelled")),
                    writtenParent: nil
                )
            }
            let ok = try HashVerifier.verifySHA512(of: localURL, matches: file.hashes.sha512)
            if !ok {
                return InstallFileResult(
                    outcome: Outcome(path: file.path, status: .failed(reason: "SHA512 mismatch")),
                    writtenParent: nil
                )
            }
            let remotePath = Self.joining(file.path, under: rootPath)
            try await Self.ensureParentDirectories(for: remotePath, client: client)
            try await client.uploadFile(at: localURL, to: remotePath)
            let parent = RemotePath.parent(of: remotePath)

            switch decision.classification {
            case .replacingExistingVersion(_, let oldFilename):
                return InstallFileResult(
                    outcome: Outcome(path: file.path, status: .updated(oldFilename: oldFilename)),
                    writtenParent: parent
                )
            case .new, .alreadyInstalled:
                return InstallFileResult(
                    outcome: Outcome(path: file.path, status: .installed),
                    writtenParent: parent
                )
            }
        } catch {
            return InstallFileResult(
                outcome: Outcome(path: file.path, status: .failed(reason: String(describing: error))),
                writtenParent: nil
            )
        }
    }

    // MARK: - Summary builder

    private func makeSummary(
        outcomes: [Outcome],
        overridesCopied: Int,
        backupArchiveURL: URL?,
        touchedParentPaths: Set<String>
    ) -> Summary {
        var installed = 0, updated = 0, alreadyInstalled = 0
        for outcome in outcomes {
            switch outcome.status {
            case .installed: installed += 1
            case .updated: updated += 1
            case .alreadyInstalled: alreadyInstalled += 1
            case .failed: break
            }
        }
        return Summary(
            installed: installed,
            updated: updated,
            alreadyInstalled: alreadyInstalled,
            overridesCopied: overridesCopied,
            outcomes: outcomes,
            backupArchiveURL: backupArchiveURL,
            touchedParentPaths: touchedParentPaths
        )
    }

    // MARK: - Path helpers

    static func joining(_ relative: String, under root: String) -> String {
        let trimmedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        let leading = trimmedRoot.hasPrefix("/") || trimmedRoot.isEmpty ? "" : "/"
        return "\(leading)\(trimmedRoot)/\(relative)"
    }

    /// Expands a written-to directory into itself plus every ancestor up to
    /// (but not including) `rootPath`. Callers signal re-enumeration for each
    /// of these so a Finder view at any intermediate level picks up new
    /// subfolders created during install. `rootPath` itself is handled
    /// separately via the server-root signal.
    static func ancestorsUpTo(rootPath: String, from parent: String) -> [String] {
        let normalizedRoot = RemotePath.normalize(rootPath)
        var result: [String] = []
        var current = RemotePath.normalize(parent)
        while current != normalizedRoot && current != RemotePath.rootPath {
            result.append(current)
            let next = RemotePath.parent(of: current)
            if next == current { break }
            current = next
        }
        return result
    }

    static func ensureParentDirectories(for path: String, client: any RemoteFileClient) async throws {
        var segments: [String] = []
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty && current != "/" && current != "." {
            segments.append(current)
            let next = (current as NSString).deletingLastPathComponent
            if next == current { break }
            current = next
        }
        for dir in segments.reversed() {
            try? await client.createDirectory(at: dir)
        }
    }
}
