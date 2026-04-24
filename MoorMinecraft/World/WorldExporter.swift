import Foundation
import MoorCore
import ZIPFoundation

/// Exports one or more world folders (`world/`, `world_nether/`,
/// `world_the_end/`) either to a **server-side** backup directory
/// (`<root>/backups/moor-world-<ISO>/`) or to a **local** `.zip` in the
/// user's real `~/Downloads/`.
///
/// SFTP has no server-side copy primitive. The server-side mode streams
/// every file down locally and re-uploads it under the backup path — 2×
/// bandwidth, but non-destructive (the live world stays in place). The
/// local mode reuses `RemoteFolderBackup` and zips each folder into a
/// single archive.
///
/// Best-effort consistency: the caller is expected to warn the user to
/// stop the server first. A running server that saves mid-walk can
/// produce a partially-written chunk file in the archive; the exporter
/// can't detect this.
public actor WorldExporter {
    public enum Destination: Sendable, Equatable {
        /// Copy into `<rootPath>/backups/moor-world-<ISO>/<folderName>/`.
        case serverBackup
        /// Download + zip into `<downloads>/<nickname>-world-<ISO>.zip`
        /// containing each folder as a top-level entry.
        case localZip(URL)
    }

    public struct Progress: Sendable {
        public enum Phase: Sendable {
            case scanning
            case downloading
            case uploading
            case zipping
        }
        public let phase: Phase
        /// Current folder name (e.g. "world", "world_nether").
        public let folder: String?
        public let filesDone: Int
        public let filesTotal: Int
        public let bytesDone: Int64
        public let bytesTotal: Int64
    }

    public struct Result: Sendable, Equatable {
        /// Where the export landed. Present for both modes.
        public let destinationDescription: String
        public let filesProcessed: Int
        public let totalBytes: Int64
        /// Server path for `.serverBackup`; `nil` for local zip.
        public let serverBackupPath: String?
        /// Local archive URL for `.localZip`; `nil` for server backup.
        public let zipURL: URL?
    }

    public init() {}

    /// Runs the export for `folders` (each is a top-level subfolder of
    /// `rootPath`, e.g. `"world"`). Calls `onProgress` from the actor;
    /// the closure is `@Sendable`, so UI layers should hop back to the
    /// main actor when consuming updates.
    public func export(
        folders: [String],
        rootPath: String,
        nickname: String,
        destination: Destination,
        client: any RemoteFileClient,
        onProgress: @Sendable @escaping (Progress) -> Void
    ) async throws -> Result {
        precondition(!folders.isEmpty, "WorldExporter needs at least one folder to export")

        let walker = RemoteFolderWalker()
        let trimmedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath

        // 1. Scan every folder up front so progress is meaningful.
        onProgress(Progress(phase: .scanning, folder: nil, filesDone: 0, filesTotal: 0, bytesDone: 0, bytesTotal: 0))
        var perFolderStats: [(name: String, path: String, files: Int, bytes: Int64)] = []
        for folder in folders {
            try Task.checkCancellation()
            let remotePath = "\(trimmedRoot)/\(folder)"
            let stats = try await walker.stats(client: client, startPath: remotePath)
            perFolderStats.append((folder, remotePath, stats.fileCount, stats.totalBytes))
        }
        let totalFiles = perFolderStats.reduce(0) { $0 + $1.files }
        let totalBytes = perFolderStats.reduce(Int64(0)) { $0 + $1.bytes }

        switch destination {
        case .serverBackup:
            return try await runServerBackup(
                folders: perFolderStats,
                trimmedRoot: trimmedRoot,
                client: client,
                totalFiles: totalFiles,
                totalBytes: totalBytes,
                onProgress: onProgress
            )
        case .localZip(let destinationURL):
            return try await runLocalZip(
                folders: perFolderStats,
                nickname: nickname,
                destinationURL: destinationURL,
                client: client,
                totalFiles: totalFiles,
                totalBytes: totalBytes,
                onProgress: onProgress
            )
        }
    }

    // MARK: - Server-side backup

    private func runServerBackup(
        folders: [(name: String, path: String, files: Int, bytes: Int64)],
        trimmedRoot: String,
        client: any RemoteFileClient,
        totalFiles: Int,
        totalBytes: Int64,
        onProgress: @Sendable @escaping (Progress) -> Void
    ) async throws -> Result {
        let stamp = Self.timestamp()
        let backupsRoot = "\(trimmedRoot)/backups"
        let backupDir = "\(backupsRoot)/moor-world-\(stamp)"

        try? await client.createDirectory(at: backupsRoot)
        try await client.createDirectory(at: backupDir)

        let fileManager = FileManager.default
        let stagingRoot = fileManager.temporaryDirectory.appendingPathComponent(
            "moor-world-export-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        let walker = RemoteFolderWalker()

        // Precompute per-folder cumulative offsets so closures can
        // capture plain `Int` values by copy rather than mutating an
        // outer `var` (which the Swift 6 sendable-checker flags).
        var downloadFileOffsets: [Int] = []
        var downloadByteOffsets: [Int64] = []
        var cumulativeFiles = 0
        var cumulativeBytes: Int64 = 0
        for folder in folders {
            downloadFileOffsets.append(cumulativeFiles)
            downloadByteOffsets.append(cumulativeBytes)
            cumulativeFiles += folder.files
            cumulativeBytes += folder.bytes
        }

        for (index, folder) in folders.enumerated() {
            try Task.checkCancellation()
            let localFolderRoot = stagingRoot.appendingPathComponent(folder.name, isDirectory: true)
            try fileManager.createDirectory(at: localFolderRoot, withIntermediateDirectories: true)

            let folderName = folder.name
            let folderFiles = folder.files
            let folderBytes = folder.bytes
            let downloadBaseFiles = downloadFileOffsets[index]
            let downloadBaseBytes = downloadByteOffsets[index]
            try await walker.download(
                client: client,
                startPath: folder.path,
                destination: localFolderRoot,
                onFileDone: { done, _ in
                    let avgPerFile = folderFiles > 0 ? folderBytes / Int64(folderFiles) : 0
                    onProgress(Progress(
                        phase: .downloading,
                        folder: folderName,
                        filesDone: downloadBaseFiles + done,
                        filesTotal: totalFiles,
                        bytesDone: downloadBaseBytes + Int64(done) * avgPerFile,
                        bytesTotal: totalBytes
                    ))
                }
            )

            // Upload phase for this folder, under backupDir/<folderName>/.
            let remoteFolderBackup = "\(backupDir)/\(folder.name)"
            try await client.createDirectory(at: remoteFolderBackup)
            let uploadBaseFiles = downloadBaseFiles
            try await Self.uploadRecursive(
                client: client,
                localRoot: localFolderRoot,
                remoteRoot: remoteFolderBackup,
                onFileDone: { done in
                    onProgress(Progress(
                        phase: .uploading,
                        folder: folderName,
                        filesDone: uploadBaseFiles + done,
                        filesTotal: totalFiles,
                        bytesDone: 0,
                        bytesTotal: totalBytes
                    ))
                }
            )
        }

        return Result(
            destinationDescription: backupDir,
            filesProcessed: totalFiles,
            totalBytes: totalBytes,
            serverBackupPath: backupDir,
            zipURL: nil
        )
    }

    // MARK: - Local zip

    private func runLocalZip(
        folders: [(name: String, path: String, files: Int, bytes: Int64)],
        nickname: String,
        destinationURL: URL,
        client: any RemoteFileClient,
        totalFiles: Int,
        totalBytes: Int64,
        onProgress: @Sendable @escaping (Progress) -> Void
    ) async throws -> Result {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(
            "moor-world-zip-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let walker = RemoteFolderWalker()
        var fileOffsets: [Int] = []
        var cumulativeFiles = 0
        for folder in folders {
            fileOffsets.append(cumulativeFiles)
            cumulativeFiles += folder.files
        }

        for (index, folder) in folders.enumerated() {
            try Task.checkCancellation()
            let localRoot = tempDir.appendingPathComponent(folder.name, isDirectory: true)
            try fileManager.createDirectory(at: localRoot, withIntermediateDirectories: true)
            let folderName = folder.name
            let baseFiles = fileOffsets[index]
            try await walker.download(
                client: client,
                startPath: folder.path,
                destination: localRoot,
                onFileDone: { done, _ in
                    onProgress(Progress(
                        phase: .downloading,
                        folder: folderName,
                        filesDone: baseFiles + done,
                        filesTotal: totalFiles,
                        bytesDone: 0,
                        bytesTotal: totalBytes
                    ))
                }
            )
        }

        onProgress(Progress(
            phase: .zipping,
            folder: nil,
            filesDone: totalFiles,
            filesTotal: totalFiles,
            bytesDone: 0,
            bytesTotal: totalBytes
        ))

        try fileManager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // If a zip with this name already exists (user exported twice in
        // the same second — rare, but), remove it so zipItem doesn't fail.
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.zipItem(at: tempDir, to: destinationURL, shouldKeepParent: false)

        return Result(
            destinationDescription: destinationURL.path,
            filesProcessed: totalFiles,
            totalBytes: totalBytes,
            serverBackupPath: nil,
            zipURL: destinationURL
        )
    }

    // MARK: - Helpers

    /// Recursively uploads every file under `localRoot` to `remoteRoot`,
    /// creating remote directories as needed. Symmetrical with
    /// `RemoteFolderWalker.download`.
    ///
    /// Collects the full local tree up front (DFS) rather than driving
    /// off `FileManager.enumerator`, which exposes a lazy iterator that
    /// isn't safely usable from async contexts in Swift 6.
    private static func uploadRecursive(
        client: any RemoteFileClient,
        localRoot: URL,
        remoteRoot: String,
        onFileDone: @Sendable @escaping (Int) -> Void
    ) async throws {
        struct Entry {
            let url: URL
            let isDirectory: Bool
        }

        let fileManager = FileManager.default
        var entries: [Entry] = []
        var stack: [URL] = [localRoot]
        while let current = stack.popLast() {
            let children = try fileManager.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for child in children {
                let values = try child.resourceValues(forKeys: [.isDirectoryKey])
                let isDir = values.isDirectory == true
                entries.append(Entry(url: child, isDirectory: isDir))
                if isDir {
                    stack.append(child)
                }
            }
        }
        // Directories before files so parents exist before their
        // children upload. contentsOfDirectory is per-level; sort by
        // path length so shorter (shallower) prefixes come first.
        entries.sort { $0.url.path.count < $1.url.path.count }

        var done = 0
        for entry in entries {
            try Task.checkCancellation()
            let relative = entry.url.path.replacingOccurrences(of: localRoot.path + "/", with: "")
            let remotePath = "\(remoteRoot)/\(relative)"
            if entry.isDirectory {
                try? await client.createDirectory(at: remotePath)
            } else {
                try await client.uploadFile(at: entry.url, to: remotePath)
                done += 1
                onFileDone(done)
            }
        }
    }

    /// ISO8601 stamp with colon→dash swap so the result is safe to use
    /// as both a filename and a remote-directory name on any filesystem.
    static func timestamp(at date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        return formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    /// Suggested local destination for the zip mode: `<downloads>/<nick>-world-<ISO>.zip`.
    public static func suggestedZipURL(nickname: String, at date: Date = Date()) -> URL {
        let downloads = ModBackup.realDownloadsDirectory()
        let stamp = timestamp(at: date)
        let cleaned = "\(nickname)-world-\(stamp)"
            .replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }
}
