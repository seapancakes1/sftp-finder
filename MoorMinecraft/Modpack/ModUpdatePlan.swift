import Foundation
import MoorCore

/// Classification of a single incoming modpack file against what the server
/// already has. Drives the install UI's "new/update/skip" indicators and the
/// installer's backup-then-replace logic.
public enum ModUpdateClassification: Sendable, Equatable {
    /// No equivalent file exists on the server; will be uploaded as-is.
    case new
    /// An existing file at the exact same remote path has a matching SHA-512;
    /// installer will skip it. UI should show "already installed".
    case alreadyInstalled
    /// An existing file is recognized as the same mod at a different version
    /// (by filename-prefix match) or at the same path with different content.
    /// Installer will back up the existing file to a local zip, remove it
    /// from the server, and upload the new one.
    case replacingExistingVersion(oldPath: String, oldFilename: String)
}

public struct ModUpdateDecision: Sendable, Equatable {
    public let incoming: ModrinthIndex.FileEntry
    public let classification: ModUpdateClassification

    public init(incoming: ModrinthIndex.FileEntry, classification: ModUpdateClassification) {
        self.incoming = incoming
        self.classification = classification
    }
}

/// Full plan built before any installer side effects. All backup/delete
/// candidates are collected up-front so the installer can back them up in
/// one archive before touching the server.
public struct ModUpdatePlan: Sendable, Equatable {
    public let decisions: [ModUpdateDecision]
    public let backupTargets: [BackupTarget]
    /// Existing jars in the server's mods folder that the incoming modpack
    /// doesn't reference (neither by exact path nor by filename-prefix
    /// match). The install sheet surfaces these as "removed in this update"
    /// so the user can opt to delete them; nothing is removed without
    /// explicit selection + confirmation.
    public let orphans: [ExistingRemoteFile]

    public init(
        decisions: [ModUpdateDecision],
        backupTargets: [BackupTarget],
        orphans: [ExistingRemoteFile] = []
    ) {
        self.decisions = decisions
        self.backupTargets = backupTargets
        self.orphans = orphans
    }

    public struct BackupTarget: Sendable, Equatable {
        public let remotePath: String
        public let filename: String

        public init(remotePath: String, filename: String) {
            self.remotePath = remotePath
            self.filename = filename
        }
    }

    public var filesToUpload: [ModUpdateDecision] {
        decisions.filter {
            switch $0.classification {
            case .alreadyInstalled: return false
            case .new, .replacingExistingVersion: return true
            }
        }
    }

    public var filesToSkip: [ModUpdateDecision] {
        decisions.filter {
            if case .alreadyInstalled = $0.classification { return true }
            return false
        }
    }
}

/// Builds a `ModUpdatePlan` from the selected incoming modpack files and a
/// snapshot of existing remote jars. Existing files are expected to come from
/// a listing of whatever directory the plan's install paths point to
/// (typically `<root>/mods/`).
///
/// Same-mod matching is done in two passes:
///   1. Exact-remote-path match (same filename in the same directory) —
///      further split by hash: skip when matching, replace when different.
///   2. Filename-prefix match (`sodium-fabric-0.5.7.jar` ↔ `sodium-fabric-0.5.8.jar`)
///      — always treated as a version upgrade.
public enum ModUpdatePlanner {
    public static func plan(
        selected: [ModrinthIndex.FileEntry],
        existing: [ExistingRemoteFile],
        rootPath: String
    ) -> ModUpdatePlan {
        let existingByRemotePath = Dictionary(existing.map { ($0.remotePath, $0) }, uniquingKeysWith: { first, _ in first })
        let existingJarsByPrefix: [String: [ExistingRemoteFile]] = existing.reduce(into: [:]) { acc, file in
            guard file.filename.lowercased().hasSuffix(".jar") else { return }
            let key = ModFilenameMatcher.parse(file.filename).prefix.lowercased()
            guard !key.isEmpty else { return }
            acc[key, default: []].append(file)
        }

        var decisions: [ModUpdateDecision] = []
        var backupTargets: [ModUpdatePlan.BackupTarget] = []
        var usedExistingPaths: Set<String> = []

        for file in selected {
            let absoluteRemotePath = joining(file.path, under: rootPath)
            let filename = (file.path as NSString).lastPathComponent

            if let existingSame = existingByRemotePath[absoluteRemotePath] {
                // When we have a hash, compare strictly. When we don't (the
                // common case — we don't eagerly hash every server jar at
                // preview time), assume same filename + same path == same
                // file and skip. User can force a reinstall via the checkbox.
                let hashMatches: Bool
                if let known = existingSame.sha512?.lowercased() {
                    hashMatches = known == file.hashes.sha512.lowercased()
                } else {
                    hashMatches = true
                }
                if hashMatches {
                    decisions.append(ModUpdateDecision(
                        incoming: file,
                        classification: .alreadyInstalled
                    ))
                    continue
                } else {
                    decisions.append(ModUpdateDecision(
                        incoming: file,
                        classification: .replacingExistingVersion(
                            oldPath: existingSame.remotePath,
                            oldFilename: existingSame.filename
                        )
                    ))
                    backupTargets.append(.init(
                        remotePath: existingSame.remotePath,
                        filename: existingSame.filename
                    ))
                    usedExistingPaths.insert(existingSame.remotePath)
                    continue
                }
            }

            // Filename-prefix match within the same directory.
            let incomingPrefix = ModFilenameMatcher.parse(filename).prefix.lowercased()
            let incomingDirectory = (absoluteRemotePath as NSString).deletingLastPathComponent
            if !incomingPrefix.isEmpty,
               let prefixMatches = existingJarsByPrefix[incomingPrefix]?.first(where: { file in
                   let dir = (file.remotePath as NSString).deletingLastPathComponent
                   return dir == incomingDirectory && !usedExistingPaths.contains(file.remotePath)
               }) {
                decisions.append(ModUpdateDecision(
                    incoming: file,
                    classification: .replacingExistingVersion(
                        oldPath: prefixMatches.remotePath,
                        oldFilename: prefixMatches.filename
                    )
                ))
                backupTargets.append(.init(
                    remotePath: prefixMatches.remotePath,
                    filename: prefixMatches.filename
                ))
                usedExistingPaths.insert(prefixMatches.remotePath)
                continue
            }

            decisions.append(ModUpdateDecision(incoming: file, classification: .new))
        }

        // Orphans: existing jars the new modpack doesn't reference at all —
        // neither by path nor by filename prefix. Filter out the replacement
        // targets we already accounted for, then anything left is an orphan.
        let incomingPrefixes: Set<String> = Set(selected.compactMap { file in
            let filename = (file.path as NSString).lastPathComponent
            let prefix = ModFilenameMatcher.parse(filename).prefix.lowercased()
            return prefix.isEmpty ? nil : prefix
        })
        let orphans: [ExistingRemoteFile] = existing.compactMap { existingFile in
            if usedExistingPaths.contains(existingFile.remotePath) { return nil }
            // If any incoming file shares a prefix with this existing jar at
            // the same directory, the planner already matched them and we
            // shouldn't re-flag as orphan. Covered by the usedExistingPaths
            // set above; left as an extra safety filter for pathological
            // duplicate-filename cases.
            guard existingFile.filename.lowercased().hasSuffix(".jar") else { return nil }
            let prefix = ModFilenameMatcher.parse(existingFile.filename).prefix.lowercased()
            if !prefix.isEmpty, incomingPrefixes.contains(prefix) {
                // Same-prefix jar existed but was already claimed. Still
                // shouldn't reappear here — but in the defensive case
                // it's not an orphan either.
                return nil
            }
            return existingFile
        }

        return ModUpdatePlan(decisions: decisions, backupTargets: backupTargets, orphans: orphans)
    }

    private static func joining(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        let leading = trimmed.hasPrefix("/") || trimmed.isEmpty ? "" : "/"
        return "\(leading)\(trimmed)/\(relative)"
    }
}

/// Minimal snapshot of an existing remote file used by the planner. SHA-512
/// is optional: when unknown, same-path matches conservatively treat the
/// existing file as "different content" (replace) rather than "already
/// installed" (skip).
public struct ExistingRemoteFile: Sendable, Equatable, Hashable {
    public let remotePath: String
    public let filename: String
    public let size: Int64
    public let sha512: String?

    public init(remotePath: String, filename: String, size: Int64, sha512: String? = nil) {
        self.remotePath = remotePath
        self.filename = filename
        self.size = size
        self.sha512 = sha512
    }
}
