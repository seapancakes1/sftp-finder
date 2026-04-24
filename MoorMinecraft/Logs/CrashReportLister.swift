import Foundation
import MoorCore

/// Lists crash reports on the server + fetches the contents of a
/// selected one. Minecraft writes crash reports to
/// `<root>/crash-reports/crash-YYYY-MM-DD_HH.MM.SS-<type>.txt` —
/// plain text, often a few KB to ~50 KB. Paper + modded servers use
/// the same path.
///
/// Kept separate from `LogFileFetcher` because crash reports are
/// pick-one-read-whole (no tail semantics needed) and their listing
/// exposes timestamps the log fetcher doesn't care about.
public struct CrashReportLister: Sendable {
    public static let folderName = "crash-reports"

    public init() {}

    /// A one-line summary of a crash report file. The UI renders these
    /// as the selectable list entries; the full body is fetched on
    /// demand via `fetchReport(path:client:)`.
    public struct Report: Sendable, Hashable, Identifiable {
        public let path: String
        public let filename: String
        public let size: Int64
        public let modifiedAt: Date?
        public var id: String { path }
    }

    public func listReports(
        rootPath: String,
        client: any RemoteFileClient
    ) async -> [Report] {
        let folderPath = join(Self.folderName, under: rootPath)
        guard let entries = try? await client.listDirectory(at: folderPath) else {
            // No crash-reports/ folder, or SFTP permission issue —
            // either way, nothing to show. Caller treats empty list
            // as "no crashes".
            return []
        }
        let reports = entries
            .filter { !$0.isDirectory && $0.name.hasSuffix(".txt") && $0.name.hasPrefix("crash-") }
            .map {
                Report(
                    path: $0.path,
                    filename: $0.name,
                    size: $0.size,
                    modifiedAt: $0.modifiedAt
                )
            }
        // Most-recent-first ordering by filename — the `crash-YYYY-MM-DD_HH.MM.SS`
        // stamp sorts lexicographically == chronologically.
        return reports.sorted { $0.filename > $1.filename }
    }

    public func fetchReport(
        path: String,
        client: any RemoteFileClient
    ) async throws -> String {
        var accumulated = Data()
        accumulated.reserveCapacity(16 * 1024)
        let stream = client.readChunks(at: path, chunkSize: 64 * 1024)
        for try await chunk in stream {
            accumulated.append(chunk)
            // Crash reports are bounded in practice. Cap at 1 MB for
            // safety; anything larger is probably a corrupted file.
            if accumulated.count > 1_048_576 { break }
        }
        return String(data: accumulated, encoding: .utf8) ?? "(This file looks like binary data and can't be shown as text.)"
    }

    // MARK: - Helpers

    private func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
