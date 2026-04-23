import Foundation
import MoorCore
import ZIPFoundation

/// Backs up a remote folder to a local `.zip` before the caller deletes it.
///
/// Pipeline:
///   1. Walk the remote folder to count files (drives the progress bar)
///   2. Recursively download every file to a temp directory
///   3. Zip the temp directory to the caller's destination URL
///   4. Clean up temp
///
/// ZIPFoundation's `FileManager.zipItem(at:to:)` does a full-tree zip
/// synchronously on a background queue. For a typical Minecraft `world/`
/// folder this step takes a few seconds; actor isolation is kept lightweight
/// so the UI can observe progress updates without contention.
public actor RemoteFolderBackup {
    public struct Progress: Sendable {
        public enum Phase: String, Sendable {
            case scanning
            case downloading
            case zipping
            case done
        }

        public let phase: Phase
        public let filesDone: Int
        public let filesTotal: Int
    }

    public init() {}

    public func backup(
        client: any RemoteFileClient,
        folderPath: String,
        destination: URL,
        onProgress: @Sendable @escaping (Progress) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(
            "moor-backup-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        onProgress(Progress(phase: .scanning, filesDone: 0, filesTotal: 0))

        let walker = RemoteFolderWalker()
        let snapshot = try await walker.stats(client: client, startPath: folderPath)
        onProgress(Progress(phase: .downloading, filesDone: 0, filesTotal: snapshot.fileCount))

        try await walker.download(
            client: client,
            startPath: folderPath,
            destination: tempDir,
            onFileDone: { done, total in
                onProgress(Progress(phase: .downloading, filesDone: done, filesTotal: total))
            }
        )

        onProgress(Progress(phase: .zipping, filesDone: snapshot.fileCount, filesTotal: snapshot.fileCount))
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // shouldKeepParent: false — we want the zip to contain the children of
        // tempDir at the archive root, not a top-level "moor-backup-<uuid>/"
        // wrapper.
        try fileManager.zipItem(at: tempDir, to: destination, shouldKeepParent: false)

        onProgress(Progress(phase: .done, filesDone: snapshot.fileCount, filesTotal: snapshot.fileCount))
    }

    /// Suggested destination filename for a backup of `folderPath` on the
    /// given connection. Placed in `~/Downloads/`, ISO8601-stamped.
    public static func suggestedDestinationURL(
        nickname: String,
        folderPath: String,
        at date: Date = Date()
    ) -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        let folderName = (folderPath as NSString).lastPathComponent.isEmpty
            ? "root"
            : (folderPath as NSString).lastPathComponent
        let cleaned = "\(nickname)-\(folderName)-\(stamp)"
            .replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }
}
