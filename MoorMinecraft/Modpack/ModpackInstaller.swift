import Foundation
import MoorCore

/// Abstraction over URL-based file downloading so tests can stub the network.
public protocol FileDownloading: Sendable {
    /// Downloads `url` to a caller-owned temporary file. Caller must delete
    /// the returned file when done. Throws on network error or non-2xx HTTP.
    func download(_ url: URL) async throws -> URL
}

public enum ModpackDownloadError: Error, LocalizedError, Equatable {
    case fileTooLarge(url: URL, reportedBytes: Int64, limitBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge(_, let reportedBytes, let limitBytes):
            let mb = Double(reportedBytes) / 1_048_576
            let capMB = Double(limitBytes) / 1_048_576
            return String(
                format: "File is %.1f MB, which exceeds Moor's %.0f MB single-mod cap. A legitimate modpack won't ship a file this large; refusing to download.",
                mb, capMB
            )
        }
    }
}

/// Default `URLSession`-backed implementation. Honors the host's redirects.
/// Enforces a per-file size cap via HEAD preflight + post-download sanity
/// check so a malicious `.mrpack` index can't point at an arbitrarily large
/// URL and exhaust disk.
public struct URLSessionDownloader: FileDownloading {
    /// 500 MB. Individual Modrinth mod files top out around 50-100 MB in
    /// practice; the cap is 5× a realistic ceiling to avoid false rejects
    /// on extreme but legitimate cases (large resource packs, shader packs).
    public static let defaultMaxFileSizeBytes: Int64 = 500 * 1_048_576

    private let session: URLSession
    private let maxFileSizeBytes: Int64

    public init(
        session: URLSession = .shared,
        maxFileSizeBytes: Int64 = URLSessionDownloader.defaultMaxFileSizeBytes
    ) {
        self.session = session
        self.maxFileSizeBytes = maxFileSizeBytes
    }

    public func download(_ url: URL) async throws -> URL {
        // HEAD preflight: catch "server says big file" before we pull any
        // body. Most CDNs (including Modrinth's) support HEAD and return
        // Content-Length. Servers that reject HEAD (405) or don't set
        // Content-Length fall through to the post-download size check.
        try await preflightSize(url: url)

        let (tempURL, response) = try await session.download(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(URLError.Code(rawValue: http.statusCode))
        }
        // Post-hoc disk-size check — catches servers that lie about
        // Content-Length or don't expose it at all. Still not perfect
        // against deliberate disk-fill (the bytes hit disk first), but the
        // caller's SHA-512 verify immediately rejects a truncated install
        // even if this didn't fire.
        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if fileSize > maxFileSizeBytes {
            try? FileManager.default.removeItem(at: tempURL)
            throw ModpackDownloadError.fileTooLarge(
                url: url,
                reportedBytes: fileSize,
                limitBytes: maxFileSizeBytes
            )
        }
        // Move out of URLSession's temp location (which disappears quickly).
        let stable = FileManager.default.temporaryDirectory
            .appendingPathComponent("moor-download-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: tempURL, to: stable)
        return stable
    }

    private func preflightSize(url: URL) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        // Don't let a slow HEAD stall the pipeline; the post-hoc check is
        // still there as a fallback if we can't preflight in time.
        req.timeoutInterval = 15
        do {
            let (_, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return }
            // `expectedContentLength` returns -1 when the header is absent.
            let reported = http.expectedContentLength
            if reported > 0, reported > maxFileSizeBytes {
                throw ModpackDownloadError.fileTooLarge(
                    url: url,
                    reportedBytes: reported,
                    limitBytes: maxFileSizeBytes
                )
            }
        } catch let error as ModpackDownloadError {
            throw error
        } catch {
            // Any other HEAD failure (405, DNS, timeout) is non-fatal —
            // the GET path + post-hoc size check still gate the install.
        }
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
        /// How many orphaned jars (present on server, absent from new
        /// modpack) the user chose to remove in this install.
        public let orphansRemoved: Int
        public let outcomes: [Outcome]
        /// Path to the local zip of replaced + orphaned jars, if the user
        /// chose local backup.
        public let backupArchiveURL: URL?
        /// Remote directory where replaced + orphaned jars were renamed, if
        /// the user chose server-side backup.
        public let serverBackupDirectoryPath: String?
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
    /// Downloads run in parallel; server writes go one at a time. Several
    /// concurrent file opens on one SFTP session crash NIOSSH (a known
    /// Citadel issue), and the client here is a single shared session.
    private let uploadGate = SerialGate()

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
        orphansToRemove: [ModUpdatePlan.BackupTarget] = [],
        useServerSideBackup: Bool = false,
        serverBackupSubfolder: String? = nil,
        serverBackupsRootPath: String? = nil,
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
        var serverBackupDir: String? = nil
        var touchedParents: Set<String> = []
        let orphansRemovedCount = orphansToRemove.count

        // Combined backup+removal set: everything the install needs to get
        // off the server (replaced old versions + user-selected orphans).
        let allRemovalTargets = plan.backupTargets + orphansToRemove

        // 1. Back up + remove in one step.
        //    - Server-side: rename each target into `<backupsRoot>/<subfolder>/`;
        //      the rename doubles as the removal, so no separate delete loop.
        //    - Local: zip them to `backupDestination`, then remove each from
        //      the server.
        //    Failed backup aborts the install so the user never loses data
        //    to a partial operation.
        if !allRemovalTargets.isEmpty {
            if useServerSideBackup,
               let subfolder = serverBackupSubfolder,
               let backupsRoot = serverBackupsRootPath {
                progress(Progress(
                    phase: .backingUp,
                    filesDone: 0,
                    filesTotal: allRemovalTargets.count,
                    currentFile: nil
                ))
                do {
                    let result = try await modBackup.moveToServerBackup(
                        targets: allRemovalTargets,
                        client: client,
                        backupsRootPath: backupsRoot,
                        subfolderName: subfolder,
                        onProgress: { done, total in
                            progress(Progress(
                                phase: .removingOldVersions,
                                filesDone: done,
                                filesTotal: total,
                                currentFile: nil
                            ))
                        }
                    )
                    serverBackupDir = result.directoryPath
                    // Every renamed-away path's parent directory is touched.
                    for target in allRemovalTargets {
                        let parent = RemotePath.parent(of: target.remotePath)
                        for ancestor in Self.ancestorsUpTo(rootPath: rootPath, from: parent) {
                            touchedParents.insert(ancestor)
                        }
                    }
                } catch {
                    outcomes.append(Outcome(
                        path: "<backup>",
                        status: .failed(reason: "Server-side backup failed: \(error). Install aborted.")
                    ))
                    progress(Progress(phase: .done, filesDone: 0, filesTotal: 0, currentFile: nil))
                    return makeSummary(
                        outcomes: outcomes,
                        overridesCopied: 0,
                        orphansRemoved: 0,
                        backupArchiveURL: nil,
                        serverBackupDirectoryPath: nil,
                        touchedParentPaths: touchedParents
                    )
                }
            } else if let backupDestination {
                progress(Progress(
                    phase: .backingUp,
                    filesDone: 0,
                    filesTotal: allRemovalTargets.count,
                    currentFile: nil
                ))
                do {
                    try await modBackup.backup(
                        targets: allRemovalTargets,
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
                        orphansRemoved: 0,
                        backupArchiveURL: nil,
                        serverBackupDirectoryPath: nil,
                        touchedParentPaths: touchedParents
                    )
                }

                // Local backup took a copy; now actually remove from server.
                progress(Progress(
                    phase: .removingOldVersions,
                    filesDone: 0,
                    filesTotal: allRemovalTargets.count,
                    currentFile: nil
                ))
                for (idx, target) in allRemovalTargets.enumerated() {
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
                            status: .failed(reason: "Couldn't remove: \(error)")
                        ))
                    }
                    progress(Progress(
                        phase: .removingOldVersions,
                        filesDone: idx + 1,
                        filesTotal: allRemovalTargets.count,
                        currentFile: target.filename
                    ))
                }
            }
            // else: no backup destination at all. We silently skip removal —
            // caller error. Existing plan.backupTargets stay in place.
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
                    orphansRemoved: orphansRemovedCount,
                    backupArchiveURL: backupArchiveURL,
                    serverBackupDirectoryPath: serverBackupDir,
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
            orphansRemoved: orphansRemovedCount,
            backupArchiveURL: backupArchiveURL,
            serverBackupDirectoryPath: serverBackupDir,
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
            await uploadGate.acquire()
            do {
                try await Self.ensureParentDirectories(for: remotePath, client: client)
                try await client.uploadFile(at: localURL, to: remotePath)
                await uploadGate.release()
            } catch {
                await uploadGate.release()
                throw error
            }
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
        orphansRemoved: Int,
        backupArchiveURL: URL?,
        serverBackupDirectoryPath: String?,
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
            orphansRemoved: orphansRemoved,
            outcomes: outcomes,
            backupArchiveURL: backupArchiveURL,
            serverBackupDirectoryPath: serverBackupDirectoryPath,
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


/// FIFO mutual exclusion for async code.
actor SerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
