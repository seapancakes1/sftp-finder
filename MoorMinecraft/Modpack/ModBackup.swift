import Foundation
import ZIPFoundation
import MoorCore

/// Packages "about to be replaced" remote jars into a local zip before the
/// installer removes them from the server. The zip lands in `~/Downloads/`
/// with a timestamped name so a user who regrets the update can just unzip
/// it and restore the old jars manually.
///
/// Also exposes a server-side variant (`moveToServerBackup`) that renames
/// jars into a `<root>/backups/<subfolder>/` directory without downloading
/// anything — faster, no local bandwidth, matches M6's spec for server-side
/// backup folders.
public struct ModBackup: Sendable {
    public struct ServerBackupResult: Sendable, Equatable {
        /// Remote directory where the backed-up jars now live.
        public let directoryPath: String
        /// How many targets the operation moved before finishing.
        public let movedCount: Int
    }

    public init() {}

    public func backup(
        targets: [ModUpdatePlan.BackupTarget],
        client: any RemoteFileClient,
        destination: URL,
        onProgress: @Sendable @escaping (Int, Int) -> Void = { _, _ in }
    ) async throws {
        guard !targets.isEmpty else { return }

        let fileManager = FileManager.default
        let workingDir = fileManager.temporaryDirectory.appendingPathComponent(
            "moor-modbackup-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: workingDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workingDir) }

        for (index, target) in targets.enumerated() {
            try Task.checkCancellation()
            // Preserve filenames in the zip root; if two targets shared a
            // filename (unusual across the same mods folder), disambiguate.
            var candidateName = target.filename
            var localURL = workingDir.appendingPathComponent(candidateName)
            var suffix = 1
            while fileManager.fileExists(atPath: localURL.path) {
                candidateName = Self.disambiguate(target.filename, suffix: suffix)
                localURL = workingDir.appendingPathComponent(candidateName)
                suffix += 1
            }
            try await client.downloadFile(at: target.remotePath, to: localURL)
            onProgress(index + 1, targets.count)
        }

        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.zipItem(at: workingDir, to: destination, shouldKeepParent: false)
    }

    /// Default destination for a modpack-update backup: a timestamped zip in
    /// the user's **real** Downloads folder (not Moor's sandboxed container
    /// Downloads, which is what `FileManager.default.urls(for: .downloadsDirectory)`
    /// would hand back and which can't be written to reliably).
    public static func suggestedDestinationURL(
        nickname: String,
        at date: Date = Date()
    ) -> URL {
        let downloads = realDownloadsDirectory()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        let cleaned = "\(nickname)-modpack-replaced-\(stamp)"
            .replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }

    /// Suggested subfolder name for a server-side backup:
    /// `moor-<kind>-<ISO8601>`. `kind` lets callers disambiguate between
    /// scan-removals, modpack-updates, etc.
    public static func suggestedServerBackupSubfolder(
        kind: String = "scan",
        at date: Date = Date()
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        return "moor-\(kind)-\(stamp)"
    }

    /// Moves each target jar into a timestamped server-side backup folder
    /// under `backupsRootPath`. Does NO local downloads — each move is a
    /// single `rename` on the server, which doubles as the removal from
    /// the source path. Returns the created directory path so the caller
    /// can surface it in the summary.
    public func moveToServerBackup(
        targets: [ModUpdatePlan.BackupTarget],
        client: any RemoteFileClient,
        backupsRootPath: String,
        subfolderName: String,
        onProgress: @Sendable @escaping (Int, Int) -> Void = { _, _ in }
    ) async throws -> ServerBackupResult {
        guard !targets.isEmpty else {
            return ServerBackupResult(directoryPath: backupsRootPath, movedCount: 0)
        }
        let trimmed = backupsRootPath.hasSuffix("/")
            ? String(backupsRootPath.dropLast())
            : backupsRootPath
        let backupDir = "\(trimmed)/\(subfolderName)"

        // Idempotent mkdir — SSH mkdir -p semantics in our impls.
        try? await client.createDirectory(at: trimmed)
        try await client.createDirectory(at: backupDir)

        var moved = 0
        var used: Set<String> = []
        for (idx, target) in targets.enumerated() {
            try Task.checkCancellation()
            var dest = "\(backupDir)/\(target.filename)"
            var suffix = 1
            while used.contains(dest) {
                dest = "\(backupDir)/\(Self.disambiguate(target.filename, suffix: suffix))"
                suffix += 1
            }
            used.insert(dest)
            try await client.rename(from: target.remotePath, to: dest)
            moved += 1
            onProgress(idx + 1, targets.count)
        }

        return ServerBackupResult(directoryPath: backupDir, movedCount: moved)
    }

    /// Returns the user's real `~/Downloads` directory, bypassing sandbox
    /// path rewriting. Requires the `com.apple.security.files.downloads.read-write`
    /// entitlement to actually write there.
    public static func realDownloadsDirectory() -> URL {
        if let home = NSHomeDirectoryForUser(NSUserName()) {
            return URL(fileURLWithPath: home).appendingPathComponent("Downloads")
        }
        // Fallback: sandbox-aware home (same as what FileManager would give).
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    private static func disambiguate(_ name: String, suffix: Int) -> String {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        if ext.isEmpty { return "\(base)-\(suffix)" }
        return "\(base)-\(suffix).\(ext)"
    }
}
