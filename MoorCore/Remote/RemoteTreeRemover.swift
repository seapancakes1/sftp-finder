import Foundation

/// The four single-request steps a depth-first delete is built from.
protocol RemoteTreeRemovalSteps: Sendable {
    /// Follows symlinks.
    func stat(_ path: String) async throws -> RemoteItem
    /// Children with symlinks reported as `.symlink`, never followed.
    func listUnresolved(_ path: String) async throws -> [RemoteItem]
    func removeFile(_ path: String) async throws
    func removeDirectory(_ path: String) async throws
}

/// Depth-first recursive delete that never descends through a symlink.
///
/// SFTP v3 as exposed by Citadel has no lstat, and `stat` follows links, so
/// "is this a directory?" is answered from the *parent's* listing, whose
/// attributes describe the entry itself (OpenSSH lstat()s directory
/// entries). Without that, deleting a symlink to a folder would empty the
/// folder it points to.
///
/// Each step is a separate operation, so callers that pool sessions can
/// swap a session between steps, and every step gets its own deadline: a
/// large tree is not one operation racing one timer.
enum RemoteTreeRemover {
    static func removeRecursively(_ path: String, using steps: some RemoteTreeRemovalSteps) async throws {
        let path = RemotePath.normalize(path)
        guard path != RemotePath.rootPath else {
            throw RemoteError.permissionDenied(path: path)
        }

        let followed: RemoteItem
        do {
            followed = try await steps.stat(path)
        } catch RemoteError.notFound {
            // Gone, or a dangling symlink (stat follows it into nothing).
            // Unlinking handles the second case and is harmless otherwise.
            try await removeIgnoringMissing(path, using: steps)
            return
        }

        guard followed.kind == .directory else {
            try await removeIgnoringMissing(path, using: steps)
            return
        }

        // A directory, or a symlink to one. Ask the parent which.
        let parent = RemotePath.parent(of: path)
        let name = RemotePath.filename(of: path)
        let siblings: [RemoteItem]
        do {
            siblings = try await steps.listUnresolved(parent)
        } catch RemoteError.notFound {
            return
        }
        guard let entry = siblings.first(where: { $0.name == name }) else {
            return // removed concurrently
        }
        if entry.kind == .directory {
            try await removeTree(path, using: steps)
        } else {
            try await removeIgnoringMissing(path, using: steps)
        }
    }

    private static func removeTree(_ directory: String, using steps: some RemoteTreeRemovalSteps) async throws {
        let children: [RemoteItem]
        do {
            children = try await steps.listUnresolved(directory)
        } catch RemoteError.notFound {
            return
        }
        for child in children {
            if child.kind == .directory {
                try await removeTree(child.path, using: steps)
            } else {
                try await removeIgnoringMissing(child.path, using: steps)
            }
        }
        do {
            try await steps.removeDirectory(directory)
        } catch RemoteError.notFound {
            // Someone else finished the job.
        }
    }

    private static func removeIgnoringMissing(_ path: String, using steps: some RemoteTreeRemovalSteps) async throws {
        do {
            try await steps.removeFile(path)
        } catch RemoteError.notFound {
        }
    }
}
