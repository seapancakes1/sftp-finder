import Foundation
import MoorCore

/// Async recursive traversal over a `RemoteFileClient` directory tree. Two
/// operating modes:
///   - `stats(...)`   — walks without downloading; produces file count + size totals
///   - `download(...)` — walks and downloads each file to a local destination,
///     preserving the relative directory structure
///
/// Both modes are cancellation-aware (`Task.checkCancellation()` between
/// directory listings) and re-throw transport errors to the caller.
public struct RemoteFolderWalker: Sendable {
    public struct Stats: Sendable {
        public let fileCount: Int
        public let totalBytes: Int64
        public let directoryCount: Int
    }

    public init() {}

    public func stats(
        client: any RemoteFileClient,
        startPath: String,
        onUpdate: @Sendable (Stats) -> Void = { _ in }
    ) async throws -> Stats {
        var fileCount = 0
        var totalBytes: Int64 = 0
        var directoryCount = 0
        var queue: [String] = [startPath]
        while let current = queue.popLast() {
            try Task.checkCancellation()
            let entries = try await client.listDirectory(at: current)
            for entry in entries {
                if entry.isDirectory {
                    directoryCount += 1
                    queue.append(entry.path)
                } else {
                    fileCount += 1
                    totalBytes += entry.size
                }
            }
            onUpdate(Stats(fileCount: fileCount, totalBytes: totalBytes, directoryCount: directoryCount))
        }
        return Stats(fileCount: fileCount, totalBytes: totalBytes, directoryCount: directoryCount)
    }

    public func download(
        client: any RemoteFileClient,
        startPath: String,
        destination: URL,
        onFileDone: @Sendable (_ filesDone: Int, _ filesTotal: Int) -> Void = { _, _ in }
    ) async throws {
        let fileManager = FileManager.default
        let stats = try await stats(client: client, startPath: startPath)
        let total = stats.fileCount
        var done = 0

        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

        var queue: [String] = [startPath]
        while let current = queue.popLast() {
            try Task.checkCancellation()
            let entries = try await client.listDirectory(at: current)
            for entry in entries {
                let relativeSub = Self.relative(entry.path, to: startPath)
                let localURL = destination.appendingPathComponent(relativeSub)
                if entry.isDirectory {
                    try fileManager.createDirectory(at: localURL, withIntermediateDirectories: true)
                    queue.append(entry.path)
                } else {
                    try fileManager.createDirectory(
                        at: localURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try await client.downloadFile(at: entry.path, to: localURL)
                    done += 1
                    onFileDone(done, total)
                }
            }
        }
    }

    static func relative(_ path: String, to root: String) -> String {
        let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(normalizedRoot) {
            return String(path.dropFirst(normalizedRoot.count))
        }
        return path
    }
}
