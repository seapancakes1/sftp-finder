import Foundation

public struct RemoteFile: Hashable, Sendable {
    public let path: String
    public let name: String
    public let size: Int64
    public let modifiedAt: Date?
    public let isDirectory: Bool
    public let permissions: UInt16?

    public init(path: String, name: String, size: Int64, modifiedAt: Date?, isDirectory: Bool, permissions: UInt16?) {
        self.path = path
        self.name = name
        self.size = size
        self.modifiedAt = modifiedAt
        self.isDirectory = isDirectory
        self.permissions = permissions
    }
}

public protocol RemoteFileClient: Sendable {
    func connect() async throws
    func disconnect() async

    func listDirectory(at path: String) async throws -> [RemoteFile]
    func downloadFile(at remotePath: String, to localURL: URL) async throws
    func uploadFile(at localURL: URL, to remotePath: String) async throws
    func createDirectory(at path: String) async throws
    func remove(at path: String) async throws
    /// Deletes a file, or a folder and everything in it. Never follows a
    /// symlink out of the folder being deleted.
    func removeRecursively(at path: String) async throws
    func rename(from oldPath: String, to newPath: String) async throws

    /// Reads a remote file in chunks without writing anything to the
    /// caller's local disk. Each `Data` yielded is one chunk (up to
    /// `chunkSize` bytes); the stream terminates when EOF is reached or
    /// throws on network / auth failure.
    ///
    /// Conformers SHOULD implement real protocol-level chunked reads when
    /// possible (SFTP reads at increasing offsets). A default
    /// implementation in the protocol extension falls back to
    /// `downloadFile` → local temp → read chunks → delete, which
    /// preserves "no persistent local file" semantics but still uses
    /// brief temp-disk space.
    func readChunks(at path: String, chunkSize: Int) -> AsyncThrowingStream<Data, Error>

    /// Like `readChunks` but starts reading at `fromOffset` bytes into
    /// the file. Used by the log viewer to tail the last N bytes of a
    /// potentially-large log without pulling the whole file. Default
    /// implementation downloads the whole file to temp then seeks;
    /// SFTP overrides to pread directly.
    func readChunks(at path: String, fromOffset: UInt64, chunkSize: Int) -> AsyncThrowingStream<Data, Error>
}

public extension RemoteFileClient {
    /// Fallback for clients without a native recursive delete: walks the
    /// tree with `listDirectory`. Production code goes through
    /// `RemoteFileSystemClient`, which uses the symlink-safe remover;
    /// this default serves test doubles and the v1 clients.
    func removeRecursively(at path: String) async throws {
        guard let entries = try? await listDirectory(at: path) else {
            try await remove(at: path)
            return
        }
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        for entry in entries {
            let childPath = "\(base)/\(entry.name)"
            if entry.isDirectory {
                try await removeRecursively(at: childPath)
            } else {
                try await remove(at: childPath)
            }
        }
        try await remove(at: path)
    }

    /// Default chunked-read implementation: downloads to a temp file,
    /// reads that file in chunks, deletes the temp when done. Used by
    /// conformers that don't have protocol-level chunk support (the FTP
    /// client). SFTP overrides this with a real offset-based read loop.
    func readChunks(at path: String, chunkSize: Int = 64 * 1024) -> AsyncThrowingStream<Data, Error> {
        readChunks(at: path, fromOffset: 0, chunkSize: chunkSize)
    }

    /// Default ranged-read implementation: downloads the whole file,
    /// seeks to `fromOffset`, reads the rest in chunks. Wasteful vs.
    /// SFTP's protocol-level pread (which the SFTP conformer overrides)
    /// but correct for FTP and other conformers that lack seek.
    func readChunks(
        at path: String,
        fromOffset: UInt64,
        chunkSize: Int = 64 * 1024
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("moor-stream-\(UUID().uuidString)")
                do {
                    try await self.downloadFile(at: path, to: tempURL)
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    let handle = try FileHandle(forReadingFrom: tempURL)
                    defer { try? handle.close() }
                    if fromOffset > 0 {
                        try handle.seek(toOffset: fromOffset)
                    }
                    while true {
                        try Task.checkCancellation()
                        let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                        if chunk.isEmpty { break }
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
