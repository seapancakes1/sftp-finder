import Foundation
import MoorCore

/// Thin wrapper around `ModBackup.moveToServerBackup` that specializes
/// the backup subfolder name for config edits. Unlike scan/modpack
/// backups, config edits back up the ORIGINAL file before overwriting
/// it — so `pathsToBackup` are full remote paths, not paired to an
/// updated-filename plan.
///
/// Separate from `ModBackup` so `BackupRotation`'s retention policy can
/// treat config backups independently (`moor-config-*` prefix).
public struct ConfigBackup: Sendable {
    private let modBackup: ModBackup

    public init(modBackup: ModBackup = ModBackup()) {
        self.modBackup = modBackup
    }

    public func backupFiles(
        _ paths: [String],
        client: any RemoteFileClient,
        rootPath: String,
        at date: Date = Date()
    ) async throws -> ModBackup.ServerBackupResult {
        guard !paths.isEmpty else {
            return ModBackup.ServerBackupResult(directoryPath: rootPath, movedCount: 0)
        }
        let targets = paths.map { path in
            ModUpdatePlan.BackupTarget(
                remotePath: path,
                filename: (path as NSString).lastPathComponent
            )
        }
        let backupsRoot = join("backups", under: rootPath)
        let subfolder = ModBackup.suggestedServerBackupSubfolder(kind: "config", at: date)
        // `moveToServerBackup` renames, which would REMOVE the original
        // from its source path. Config edits need the original to stay
        // where it is (so the new bytes overwrite it cleanly). So we
        // download + upload-to-backup instead.
        try await Self.ensureDirectory(backupsRoot, client: client)
        let backupDir = join(subfolder, under: backupsRoot)
        try await Self.ensureDirectory(backupDir, client: client)

        let fm = FileManager.default
        let workingDir = fm.temporaryDirectory.appendingPathComponent(
            "moor-configbackup-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: workingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workingDir) }

        var used = Set<String>()
        for target in targets {
            try Task.checkCancellation()
            var filename = target.filename
            var suffix = 1
            while used.contains(filename) {
                filename = Self.disambiguate(target.filename, suffix: suffix)
                suffix += 1
            }
            used.insert(filename)
            let localTemp = workingDir.appendingPathComponent(filename)
            do {
                try await client.downloadFile(at: target.remotePath, to: localTemp)
            } catch {
                // File might not exist on the server yet (user is saving
                // a new file). Treat as non-fatal for the backup pass.
                MoorLog.minecraft.debug(
                    "ConfigBackup: skipping missing source \(target.remotePath, privacy: .public)"
                )
                continue
            }
            let destPath = join(filename, under: backupDir)
            try await client.uploadFile(at: localTemp, to: destPath)
        }
        return ModBackup.ServerBackupResult(directoryPath: backupDir, movedCount: targets.count)
    }

    // MARK: - Helpers

    /// mkdir that succeeds when the folder already exists. `backups/` exists
    /// after the first backup, and v1's client reports that as a plain
    /// failure, so check for the folder before giving up.
    static func ensureDirectory(_ path: String, client: any RemoteFileClient) async throws {
        do {
            try await client.createDirectory(at: path)
        } catch {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            let siblings = try await client.listDirectory(at: parent.isEmpty ? "/" : parent)
            guard siblings.contains(where: { $0.name == name && $0.isDirectory }) else { throw error }
        }
    }

    private func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }

    private static func disambiguate(_ name: String, suffix: Int) -> String {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        if ext.isEmpty { return "\(base)-\(suffix)" }
        return "\(base)-\(suffix).\(ext)"
    }
}
