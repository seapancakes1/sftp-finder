import Foundation

/// A `RemoteFileSystem` that fails every call with one error. The extension
/// uses it for a server whose sessions can't be built (missing credentials,
/// unsupported protocol), so the server folder still appears and its
/// decoration shows the problem. The alternative, dropping the server, would
/// delete its folder from Finder.
public struct UnavailableFileSystem: RemoteFileSystem {
    public let error: RemoteError

    public init(error: RemoteError) {
        self.error = error
    }

    public func list(_ path: String) async throws -> [RemoteItem] { throw error }
    public func stat(_ path: String) async throws -> RemoteItem { throw error }
    public func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem { throw error }
    public func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem { throw error }
    public func createDirectory(_ path: String) async throws -> RemoteItem { throw error }
    public func removeFile(_ path: String) async throws { throw error }
    public func removeDirectory(_ path: String) async throws { throw error }
    public func removeRecursively(_ path: String) async throws { throw error }
    public func rename(_ oldPath: String, to newPath: String) async throws { throw error }
}
