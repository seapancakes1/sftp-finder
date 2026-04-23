import Foundation
import MoorCore

/// Headless scan of a server's `mods/` folder to count how many mods
/// have a newer Modrinth-compatible version than what's installed.
/// Parallel to `ScanModsModel`'s update-detection pass but without the
/// UI / advisory / backup machinery — it's meant to run quietly in the
/// background on a daily cadence.
///
/// The heavy lifting (stream-hash + Modrinth lookup + compatibility
/// filter) is the same as the interactive Scan Mods path. Keeping both
/// alive as separate code for now; a future refactor can extract a
/// shared "update scanner" service if duplication drifts.
public actor ModUpdateChecker {
    public init() {}

    /// Runs a full update-check pass for one connection. Never throws —
    /// any failure writes a `succeeded: false` snapshot so the VM
    /// knows to retry later. Returns the snapshot so the caller can
    /// persist + post notifications.
    public func check(
        connection: ServerConnection,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore,
        detection: MinecraftDetection,
        cache: ScanResultCache? = nil
    ) async -> ModUpdateSnapshot {
        let detector = ClientModDetector()
        let now = Date()
        do {
            let client = try RemoteFileClientFactory.make(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            try await client.connect()
            defer { Task { await client.disconnect() } }

            let modsPath = Self.join("mods", under: detection.rootPath)
            let entries = try await client.listDirectory(at: modsPath)
            let jars = entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".jar") }
            guard !jars.isEmpty else {
                return ModUpdateSnapshot(
                    connectionID: connection.id,
                    checkedAt: now,
                    updatedFiles: [],
                    succeeded: true
                )
            }

            // Serial reads: NIOSSH's SSH child-channel state machine
            // hits a precondition failure when multiple parallel file
            // opens race on the same SFTP session (observed on macOS
            // 26.3 with Citadel 0.12.1). Background checks are non-
            // urgent — one jar at a time is plenty, and stability
            // beats throughput here.
            var updatedFiles: [String] = []
            for remote in jars {
                if Task.isCancelled { break }
                if let path = await Self.probeOne(
                    remote: remote,
                    detector: detector,
                    detection: detection,
                    client: client,
                    cache: cache
                ) {
                    updatedFiles.append(path)
                }
            }
            return ModUpdateSnapshot(
                connectionID: connection.id,
                checkedAt: now,
                updatedFiles: updatedFiles,
                succeeded: true
            )
        } catch {
            return ModUpdateSnapshot(
                connectionID: connection.id,
                checkedAt: now,
                updatedFiles: [],
                succeeded: false,
                errorMessage: String(describing: error)
            )
        }
    }

    /// Checks one jar. Returns its remote path when a compatible
    /// update exists, nil otherwise. Silent on errors — the caller
    /// only needs the count-of-outdated.
    private static func probeOne(
        remote: RemoteFile,
        detector: ClientModDetector,
        detection: MinecraftDetection,
        client: any RemoteFileClient,
        cache: ScanResultCache?
    ) async -> String? {
        // Cache hit: reuse the prior classification + update verdict.
        // `latestVersion != nil` means a compatible newer version was
        // cached; surface the jar's path to count it as "has update".
        let cacheKey = ScanResultCache.Key(filename: remote.name, size: remote.size)
        if let cache, let cached = await cache.get(cacheKey) {
            return cached.latestVersion != nil ? remote.path : nil
        }

        let sha1: String?
        do {
            let chunks = client.readChunks(at: remote.path, chunkSize: 64 * 1024)
            sha1 = try await HashVerifier.sha1HexStreaming(chunks: chunks)
        } catch {
            return nil
        }
        guard let sha1 else { return nil }
        let classification = await detector.classifyByHash(
            sha1: sha1,
            filename: remote.name,
            allowNetwork: true
        )
        // Find the project + current version. DB-classified mods still
        // need update checks — a client-only mod like Sodium publishes
        // new versions all the time, and the user might want them.
        // Fall through to Modrinth's sha1 lookup when the classifier
        // short-circuited on the bundled DB.
        let modrinth = ModrinthClient()
        let projectID: String
        let currentVersionID: String
        if case .modrinthAPI(let summary) = classification.source {
            projectID = summary.projectID
            currentVersionID = summary.versionID
        } else if let summary = try? await modrinth.lookupVersionBySHA1(sha1) {
            projectID = summary.projectID
            currentVersionID = summary.versionID
        } else {
            // Truly unknown to Modrinth — can't check updates. Cache
            // the classification so we don't redo this work next time.
            if let cache {
                await cache.set(cacheKey, ScanResultCache.CachedResult(
                    sha1: sha1,
                    classification: classification,
                    latestVersion: nil,
                    cachedAt: Date()
                ))
            }
            return nil
        }
        guard let versions = try? await modrinth.getProjectVersions(projectID: projectID) else {
            return nil
        }
        let compatible = versions.filter { isCompatible($0, with: detection) }
        let sorted = compatible.sorted { ($0.datePublished ?? "") > ($1.datePublished ?? "") }
        let newest = sorted.first
        let hasUpdate = newest != nil && newest?.id != currentVersionID

        if let cache {
            // Build a cache-side LatestVersionInfo when we actually
            // have one; otherwise nil so the interactive scan knows
            // to suppress the update pill.
            var cachedLatest: ScanResultCache.LatestVersionInfo?
            if hasUpdate,
               let newest,
               let file = newest.files.first,
               let url = URL(string: file.url),
               let sha512 = file.hashes.sha512 {
                cachedLatest = ScanResultCache.LatestVersionInfo(
                    versionName: newest.versionNumber ?? newest.name ?? newest.id,
                    versionID: newest.id,
                    filename: file.filename,
                    downloadURL: url,
                    sha512: sha512
                )
            }
            await cache.set(cacheKey, ScanResultCache.CachedResult(
                sha1: sha1,
                classification: classification,
                latestVersion: cachedLatest,
                cachedAt: Date()
            ))
        }
        return hasUpdate ? remote.path : nil
    }

    /// Strict match — same `UpdateEligibility` rule the interactive
    /// Scan Mods uses. Critical that both paths agree: if the sidebar
    /// badge says "3 updates" but clicking Review shows none, that's a
    /// worse UX than showing nothing at all.
    private static func isCompatible(
        _ version: ModrinthClient.VersionResponse,
        with detection: MinecraftDetection
    ) -> Bool {
        UpdateEligibility.isEligible(
            gameVersions: version.gameVersions,
            loaders: version.loaders,
            serverMinecraftVersion: detection.minecraftVersion,
            serverEngine: detection.engine
        )
    }

    private static func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
