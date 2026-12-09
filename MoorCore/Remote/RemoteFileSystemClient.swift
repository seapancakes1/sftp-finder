import Foundation

/// Presents a `RemoteFileSystem` through the older `RemoteFileClient`
/// API that the app's features (Minecraft tools, config editor, log viewer,
/// guided delete) are written against. They then share the remote layer's
/// session handling — bounded concurrency, deadlines, reconnects, atomic
/// uploads — instead of driving a raw Citadel or libcurl client.
///
/// Semantics match the original clients: `createDirectory` fails if the folder
/// exists, `remove` deletes a file or an empty folder, and `rename` fails
/// if the target exists.
public final class RemoteFileSystemClient: RemoteFileClient {
    public let fileSystem: any RemoteFileSystem
    private let onDisconnect: @Sendable () async -> Void

    /// - Parameter onDisconnect: runs on `disconnect()`; owners of a
    ///   dedicated pool shut it down here.
    public init(fileSystem: any RemoteFileSystem, onDisconnect: @escaping @Sendable () async -> Void = {}) {
        self.fileSystem = fileSystem
        self.onDisconnect = onDisconnect
    }

    /// Sessions open on first use; this only checks that the server is
    /// reachable and accepts the credentials, so callers fail early.
    public func connect() async throws {
        _ = try await fileSystem.list(RemotePath.rootPath)
    }

    public func disconnect() async {
        await onDisconnect()
    }

    public func listDirectory(at path: String) async throws -> [RemoteFile] {
        try await fileSystem.list(path).map(Self.remoteFile)
    }

    public func downloadFile(at remotePath: String, to localURL: URL) async throws {
        _ = try await fileSystem.download(remotePath, to: localURL, progress: nil)
    }

    public func uploadFile(at localURL: URL, to remotePath: String) async throws {
        _ = try await fileSystem.upload(from: localURL, to: remotePath, progress: nil)
    }

    public func createDirectory(at path: String) async throws {
        _ = try await fileSystem.createDirectory(path)
    }

    public func remove(at path: String) async throws {
        let item = try await fileSystem.stat(path)
        if item.kind == .directory {
            try await fileSystem.removeDirectory(path)
        } else {
            try await fileSystem.removeFile(path)
        }
    }

    public func removeRecursively(at path: String) async throws {
        try await fileSystem.removeRecursively(path)
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        try await fileSystem.rename(oldPath, to: newPath)
    }

    static func remoteFile(_ item: RemoteItem) -> RemoteFile {
        RemoteFile(
            path: item.path,
            name: item.name,
            size: item.size,
            modifiedAt: item.modifiedAt,
            isDirectory: item.kind == .directory,
            permissions: item.permissions
        )
    }
}
