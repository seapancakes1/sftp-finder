import Foundation
import MoorCore

/// Pulls the tail of a Minecraft log file over SFTP. Log files on busy
/// servers grow into the tens of megabytes; always downloading the
/// whole thing each time the user opens the viewer would be slow +
/// wasteful. `LogFileFetcher` stats the file first, then pulls the
/// last `byteCap` bytes via `readChunks(at:fromOffset:)`.
///
/// Non-intrusive by design: caller explicitly invokes `fetchTail` each
/// time. No background polling. The viewer's Refresh button is the
/// only trigger besides initial open.
public struct LogFileFetcher: Sendable {
    /// How much of the tail to pull on each fetch. 1 MB translates to
    /// roughly 4–10k lines — enough for most debugging sessions
    /// without hauling 50 MB of pre-crash noise.
    public static let defaultByteCap: Int64 = 1_048_576

    public let byteCap: Int64

    public init(byteCap: Int64 = LogFileFetcher.defaultByteCap) {
        self.byteCap = byteCap
    }

    /// Returns the log file's last `byteCap` bytes as UTF-8 text,
    /// plus the full file size for the UI's "Showing last X of Y MB"
    /// copy. When the tail starts mid-line, the leading partial line
    /// is trimmed so the first parsed entry is a clean prefix match.
    public struct Tail: Sendable, Equatable {
        public let text: String
        public let totalBytes: Int64
        public let startOffset: UInt64
        public var isFullFile: Bool { startOffset == 0 }
    }

    public func fetchTail(
        path: String,
        client: any RemoteFileClient
    ) async throws -> Tail {
        // Stat via listDirectory on the parent + match by name. Works
        // across both SFTP and FTP without adding a protocol method.
        let parent = (path as NSString).deletingLastPathComponent
        let filename = (path as NSString).lastPathComponent
        let entries = try await client.listDirectory(at: parent)
        guard let entry = entries.first(where: { $0.name == filename }) else {
            throw LogFetchError.fileNotFound(path: path)
        }
        let totalBytes = entry.size
        let startOffset: UInt64 = {
            guard totalBytes > byteCap else { return 0 }
            return UInt64(totalBytes - byteCap)
        }()

        var accumulated = Data()
        accumulated.reserveCapacity(Int(min(totalBytes, byteCap)))
        let stream = client.readChunks(at: path, fromOffset: startOffset, chunkSize: 64 * 1024)
        for try await chunk in stream {
            accumulated.append(chunk)
        }

        // Drop a leading partial line when we started mid-file — the
        // first byte is almost certainly in the middle of a line, so
        // its presence would confuse the parser.
        if startOffset > 0, let newlineIndex = accumulated.firstIndex(of: 0x0A) {
            accumulated = accumulated.subdata(in: (newlineIndex + 1)..<accumulated.count)
        }
        let text = String(data: accumulated, encoding: .utf8) ?? ""
        return Tail(text: text, totalBytes: totalBytes, startOffset: startOffset)
    }
}

public enum LogFetchError: Error, LocalizedError {
    case fileNotFound(path: String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path): return "Log file not found at \(path)"
        }
    }
}
