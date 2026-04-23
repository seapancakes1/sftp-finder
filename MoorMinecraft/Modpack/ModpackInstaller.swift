import Foundation
import MoorCore

/// Abstraction over URL-based file downloading so tests can stub the network.
public protocol FileDownloading: Sendable {
    /// Downloads `url` to a caller-owned temporary file. Caller must delete
    /// the returned file when done. Throws on network error or non-2xx HTTP.
    func download(_ url: URL) async throws -> URL
}

/// Default `URLSession`-backed implementation. Honors the host's redirects.
public struct URLSessionDownloader: FileDownloading {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func download(_ url: URL) async throws -> URL {
        let (tempURL, response) = try await session.download(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw URLError(URLError.Code(rawValue: http.statusCode))
        }
        // Move out of URLSession's temp location (which disappears quickly).
        let stable = FileManager.default.temporaryDirectory
            .appendingPathComponent("moor-download-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: tempURL, to: stable)
        return stable
    }
}

/// Orchestrates the end-to-end `.mrpack` → server install. Mod files are
/// downloaded from their Modrinth CDN URLs, SHA512-verified, and uploaded
/// via the injected `RemoteFileClient`. Overrides are extracted from the
/// `.mrpack` zip and uploaded after mods, with `server-overrides/` layered
/// on top of `overrides/` per spec.
///
/// Concurrency: a single `TaskGroup` keeps `concurrency` file pipelines
/// in-flight. Each pipeline is download → hash-verify → upload. Uploads
/// serialize naturally on the shared client actor.
public actor ModpackInstaller {
    public struct Progress: Sendable {
        public enum Phase: String, Sendable {
            case preparing
            case downloading
            case applyingOverrides
            case done
        }
        public let phase: Phase
        public let filesDone: Int
        public let filesTotal: Int
        public let currentFile: String?

        public init(phase: Phase, filesDone: Int, filesTotal: Int, currentFile: String?) {
            self.phase = phase
            self.filesDone = filesDone
            self.filesTotal = filesTotal
            self.currentFile = currentFile
        }
    }

    public struct Outcome: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let path: String
        public let status: Status

        public enum Status: Sendable, Equatable {
            case installed
            case skippedClientOnly
            case failed(reason: String)
        }

        public init(path: String, status: Status, id: UUID = UUID()) {
            self.id = id
            self.path = path
            self.status = status
        }
    }

    public struct Summary: Sendable {
        public let installed: Int
        public let skippedClientOnly: Int
        public let overridesCopied: Int
        public let outcomes: [Outcome]

        public var failures: [Outcome] {
            outcomes.filter {
                if case .failed = $0.status { return true }
                return false
            }
        }
    }

    private let downloader: any FileDownloading
    private let reader: MRPackReader

    public init(
        downloader: any FileDownloading = URLSessionDownloader(),
        reader: MRPackReader = MRPackReader()
    ) {
        self.downloader = downloader
        self.reader = reader
    }

    public func install(
        index: ModrinthIndex,
        mrpackURL: URL,
        client: any RemoteFileClient,
        rootPath: String,
        concurrency: Int = 4,
        progress: @Sendable @escaping (Progress) -> Void
    ) async -> Summary {
        progress(Progress(phase: .preparing, filesDone: 0, filesTotal: 0, currentFile: nil))

        let toInstall = index.files.filter { $0.shouldInstallOnServer }
        let skippedClientOnly = index.files.count - toInstall.count

        progress(Progress(
            phase: .downloading,
            filesDone: 0,
            filesTotal: toInstall.count,
            currentFile: nil
        ))

        var outcomes: [Outcome] = []
        var done = 0

        await withTaskGroup(of: Outcome.self) { group in
            let limit = max(1, min(concurrency, toInstall.count))
            var iterator = toInstall.makeIterator()
            for _ in 0..<limit {
                if let next = iterator.next() {
                    group.addTask { [downloader, self] in
                        await self.installFile(next, client: client, rootPath: rootPath, downloader: downloader)
                    }
                }
            }
            while let outcome = await group.next() {
                outcomes.append(outcome)
                done += 1
                progress(Progress(
                    phase: .downloading,
                    filesDone: done,
                    filesTotal: toInstall.count,
                    currentFile: outcome.path
                ))
                if let next = iterator.next() {
                    group.addTask { [downloader, self] in
                        await self.installFile(next, client: client, rootPath: rootPath, downloader: downloader)
                    }
                }
            }
        }

        // Overrides. Spec: apply `overrides/` first, then `server-overrides/`
        // (overwrites). Within each, path order for reproducibility.
        let overrideEntries: [MRPackReader.OverrideEntry]
        do {
            overrideEntries = try reader.listOverrides(from: mrpackURL)
        } catch {
            outcomes.append(Outcome(
                path: "<overrides>",
                status: .failed(reason: "Could not list overrides: \(error)")
            ))
            let summary = makeSummary(outcomes: outcomes, skippedClientOnly: skippedClientOnly, overridesCopied: 0)
            progress(Progress(phase: .done, filesDone: done, filesTotal: toInstall.count, currentFile: nil))
            return summary
        }

        let sortedOverrides = overrideEntries.sorted { a, b in
            if a.kind == b.kind { return a.relativePath < b.relativePath }
            return a.kind == .overrides
        }

        progress(Progress(
            phase: .applyingOverrides,
            filesDone: 0,
            filesTotal: sortedOverrides.count,
            currentFile: nil
        ))

        var overridesCopied = 0
        for (idx, entry) in sortedOverrides.enumerated() {
            if Task.isCancelled {
                outcomes.append(Outcome(path: entry.relativePath, status: .failed(reason: "Cancelled")))
                continue
            }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("moor-override-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                try reader.extract(entry, from: mrpackURL, to: temp)
                let remotePath = Self.joining(entry.relativePath, under: rootPath)
                try await Self.ensureParentDirectories(for: remotePath, client: client)
                try await client.uploadFile(at: temp, to: remotePath)
                overridesCopied += 1
            } catch {
                outcomes.append(Outcome(
                    path: entry.relativePath,
                    status: .failed(reason: "override: \(error)")
                ))
            }
            progress(Progress(
                phase: .applyingOverrides,
                filesDone: idx + 1,
                filesTotal: sortedOverrides.count,
                currentFile: entry.relativePath
            ))
        }

        progress(Progress(phase: .done, filesDone: done, filesTotal: toInstall.count, currentFile: nil))
        return makeSummary(
            outcomes: outcomes,
            skippedClientOnly: skippedClientOnly,
            overridesCopied: overridesCopied
        )
    }

    // MARK: - Per-file pipeline

    private func installFile(
        _ file: ModrinthIndex.FileEntry,
        client: any RemoteFileClient,
        rootPath: String,
        downloader: any FileDownloading
    ) async -> Outcome {
        guard let downloadURL = file.downloads.first else {
            return Outcome(path: file.path, status: .failed(reason: "Empty downloads[] in index"))
        }
        if Task.isCancelled {
            return Outcome(path: file.path, status: .failed(reason: "Cancelled"))
        }
        do {
            let localURL = try await downloader.download(downloadURL)
            defer { try? FileManager.default.removeItem(at: localURL) }
            if Task.isCancelled {
                return Outcome(path: file.path, status: .failed(reason: "Cancelled"))
            }
            let ok = try HashVerifier.verifySHA512(of: localURL, matches: file.hashes.sha512)
            if !ok {
                return Outcome(path: file.path, status: .failed(reason: "SHA512 mismatch"))
            }
            let remotePath = Self.joining(file.path, under: rootPath)
            try await Self.ensureParentDirectories(for: remotePath, client: client)
            try await client.uploadFile(at: localURL, to: remotePath)
            return Outcome(path: file.path, status: .installed)
        } catch {
            return Outcome(path: file.path, status: .failed(reason: String(describing: error)))
        }
    }

    // MARK: - Summary builder

    private func makeSummary(
        outcomes: [Outcome],
        skippedClientOnly: Int,
        overridesCopied: Int
    ) -> Summary {
        let installed = outcomes.filter {
            if case .installed = $0.status { return true }
            return false
        }.count
        return Summary(
            installed: installed,
            skippedClientOnly: skippedClientOnly,
            overridesCopied: overridesCopied,
            outcomes: outcomes
        )
    }

    // MARK: - Path helpers

    static func joining(_ relative: String, under root: String) -> String {
        let trimmedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        let leading = trimmedRoot.hasPrefix("/") || trimmedRoot.isEmpty ? "" : "/"
        return "\(leading)\(trimmedRoot)/\(relative)"
    }

    /// Best-effort recursive parent-directory creation. `RemoteFileClient.createDirectory`
    /// per-protocol treats "already exists" as a non-error in our implementations;
    /// `try?` absorbs any residual ambiguity so uploads aren't blocked by a
    /// harmless "already exists".
    static func ensureParentDirectories(for path: String, client: any RemoteFileClient) async throws {
        var segments: [String] = []
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty && current != "/" && current != "." {
            segments.append(current)
            let next = (current as NSString).deletingLastPathComponent
            if next == current { break }
            current = next
        }
        for dir in segments.reversed() {
            try? await client.createDirectory(at: dir)
        }
    }
}
