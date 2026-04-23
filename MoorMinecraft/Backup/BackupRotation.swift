import Foundation
import MoorCore

/// Prunes old `moor-<kind>-<timestamp>` backup folders on the server so
/// they don't accumulate forever. Callers run this after a successful
/// backup write (scan apply, modpack install) to keep the most recent
/// N per prefix and delete the rest. Best-effort — rotation failures
/// are non-fatal, they just mean the server keeps a few extra folders
/// until the next run.
public struct BackupRotation: Sendable {
    public struct Policy: Sendable, Equatable {
        /// Folder-name prefix to match. Example: `"moor-scan-"` catches
        /// `moor-scan-2026-04-23T…`.
        public let kindPrefix: String
        /// How many of the newest matching folders to keep.
        public let keepCount: Int

        public init(kindPrefix: String, keepCount: Int) {
            self.kindPrefix = kindPrefix
            self.keepCount = keepCount
        }
    }

    /// Preset policy set covering every backup kind Moor writes today.
    /// Callers pass this unless they need different retention.
    /// `moor-plugin-scan-` and `moor-config-` got added as M7/M8 landed
    /// their respective flows; retention is tuned independently so a
    /// heavy config-edit cadence can't evict scan history.
    public static let defaultPolicies: [Policy] = [
        Policy(kindPrefix: "moor-scan-", keepCount: 5),
        Policy(kindPrefix: "moor-plugin-scan-", keepCount: 5),
        Policy(kindPrefix: "moor-modpack-", keepCount: 3),
        Policy(kindPrefix: "moor-config-", keepCount: 5)
    ]

    public init() {}

    /// Lists `backupsRootPath`, groups its direct children by prefix,
    /// and removes all but the newest `keepCount` per policy. Folder
    /// names match the ISO-8601-ish timestamp we write in
    /// `ModBackup.suggestedServerBackupSubfolder`, so lexicographic
    /// sorting matches chronological order.
    ///
    /// Returns a map of prefix → pruned count. Missing backups dir,
    /// permission errors, or individual delete failures are logged
    /// + swallowed; the map reflects only what actually got pruned.
    @discardableResult
    public func apply(
        rootBackupsPath: String,
        client: any RemoteFileClient,
        policies: [Policy] = Self.defaultPolicies
    ) async -> [String: Int] {
        guard !policies.isEmpty else { return [:] }

        let entries: [RemoteFile]
        do {
            entries = try await client.listDirectory(at: rootBackupsPath)
        } catch {
            MoorLog.minecraft.debug(
                "BackupRotation: couldn't list \(rootBackupsPath, privacy: .public) — \(String(describing: error), privacy: .public)"
            )
            return [:]
        }

        let trimmed = rootBackupsPath.hasSuffix("/")
            ? String(rootBackupsPath.dropLast())
            : rootBackupsPath

        var pruned: [String: Int] = [:]
        for policy in policies {
            let matching = entries
                .filter { $0.isDirectory && $0.name.hasPrefix(policy.kindPrefix) }
                // Newest first (timestamp is a suffix, so descending
                // lex order == most-recent first).
                .sorted { $0.name > $1.name }

            guard matching.count > policy.keepCount else { continue }
            let toDelete = matching.dropFirst(policy.keepCount)
            var removed = 0
            for entry in toDelete {
                let remotePath = "\(trimmed)/\(entry.name)"
                do {
                    try await removeDirectoryRecursively(at: remotePath, client: client)
                    removed += 1
                } catch {
                    MoorLog.minecraft.debug(
                        "BackupRotation: couldn't remove \(remotePath, privacy: .public) — \(String(describing: error), privacy: .public)"
                    )
                }
            }
            if removed > 0 {
                pruned[policy.kindPrefix] = removed
            }
        }
        return pruned
    }

    /// Deletes a directory and everything under it. SFTP `rmdir` refuses
    /// non-empty dirs, so walk the tree bottom-up. Depth is bounded in
    /// practice — backup folders hold a flat list of jars — but we still
    /// recurse safely in case a future backup kind adds subdirs.
    private func removeDirectoryRecursively(
        at path: String,
        client: any RemoteFileClient
    ) async throws {
        let entries = try await client.listDirectory(at: path)
        for entry in entries {
            let childPath = "\(path)/\(entry.name)"
            if entry.isDirectory {
                try await removeDirectoryRecursively(at: childPath, client: client)
            } else {
                try await client.remove(at: childPath)
            }
        }
        try await client.remove(at: path)
    }
}
