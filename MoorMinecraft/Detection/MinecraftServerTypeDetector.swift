import Foundation
import MoorCore

/// Heuristic-based classification of a connected server as "Minecraft" or not,
/// with engine sub-classification when possible.
///
/// Protocol: `ServerTypeDetector` from MoorCore. This type is used by
/// `MoorMinecraftPlugin` as its detection implementation; tests construct it
/// directly and drive it with stub `RemoteFileClient`s.
public struct MinecraftServerTypeDetector: Sendable {
    /// Minimum number of signal files/folders that must be present for the
    /// heuristic to conclude "this is a Minecraft server."
    public static let signalThreshold = 2

    /// Cap on how many first-level subdirectories we'll peek into when the
    /// configured root doesn't itself look Minecraft-shaped. Keeps us off the
    /// hot path of a huge homedir while still catching the common panel
    /// layout where the server lives one folder deep.
    public static let subfolderScanLimit = 20

    /// Cap on second-level subdirectories to scan (per first-level parent)
    /// when no first-level match is found. Handles layouts like
    /// `/home/container/servers/survival/` where the MC install is two
    /// folders deep.
    public static let secondLevelScanLimit = 10

    /// Names we'll always try to descend into first when hunting for a
    /// Minecraft instance. Hosting panels commonly use these as parent
    /// folders; preferring them means we hit real servers faster than
    /// brute-forcing alphabetical order.
    public static let preferredParentHints: Set<String> = [
        "minecraft", "server", "servers", "mc", "game", "games", "instance", "instances"
    ]

    /// Standard Minecraft server signals by root entry name, paired with
    /// whether the signal is expected to be a directory.
    private static let signals: [(name: String, isDirectory: Bool, folder: MinecraftDetection.MinecraftFolder?)] = [
        ("mods", true, .mods),
        ("plugins", true, .plugins),
        ("world", true, .world),
        ("world_nether", true, .worldNether),
        ("world_the_end", true, .worldTheEnd),
        ("config", true, .config),
        ("server.properties", false, nil),
        ("eula.txt", false, nil),
    ]

    public init() {}

    /// Tries to classify the configured root first; if that fails, walks
    /// up to two levels deep looking for a Minecraft-shaped folder. Handles
    /// three layouts in order:
    ///   1. `<root>` is the server (most common).
    ///   2. `<root>/<name>` is the server. Common on hosting panels that
    ///      drop users in a home/container and put the server in a subfolder
    ///      like `minecraft/` or `server/`.
    ///   3. `<root>/<outer>/<inner>` is the server. Example:
    ///      `/home/container/servers/survival/`.
    ///
    /// Preferred parent-folder names (`minecraft`, `server`, `servers`, …)
    /// are probed first so multi-server layouts find the right one quickly.
    /// Scan is bounded by `subfolderScanLimit` + `secondLevelScanLimit` to
    /// avoid pathological walks on huge homedirs.
    ///
    /// When the match is at a subfolder, the returned `MinecraftDetection`
    /// carries that subfolder as `rootPath` — so Quick Access buttons and
    /// protected-path registration both point at the right place without the
    /// user needing to edit their connection's default path.
    public func detect(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> MinecraftDetection? {
        // Layer 1: the configured root itself.
        let rootEntries = try await client.listDirectory(at: rootPath)
        if let detection = classify(connectionID: connection.id, atPath: rootPath, entries: rootEntries) {
            let enriched = await enrichWithLauncherVersions(
                detection: detection,
                entries: rootEntries,
                client: client
            )
            MoorLog.minecraft.info("Minecraft signals at root \(rootPath, privacy: .public)")
            return enriched
        }

        let firstLevel = prioritizedCandidates(
            rootEntries,
            limit: Self.subfolderScanLimit
        )

        // Layer 2: each first-level subdirectory.
        for candidate in firstLevel {
            guard let entries = try? await safeListDirectory(at: candidate.path, client: client) else { continue }
            if let detection = classify(
                connectionID: connection.id,
                atPath: candidate.path,
                entries: entries
            ) {
                let enriched = await enrichWithLauncherVersions(
                    detection: detection,
                    entries: entries,
                    client: client
                )
                MoorLog.minecraft.info(
                    "Minecraft signals in first-level subfolder \(candidate.path, privacy: .public)"
                )
                return enriched
            }
        }

        // Layer 3: two levels deep. Reuses the first-level listings — we
        // already paid for them — so the only new I/O is one listDirectory
        // per second-level candidate we inspect.
        for candidate in firstLevel {
            guard let firstLevelEntries = try? await safeListDirectory(at: candidate.path, client: client) else {
                continue
            }
            let secondLevel = prioritizedCandidates(
                firstLevelEntries,
                limit: Self.secondLevelScanLimit
            )
            for inner in secondLevel {
                guard let entries = try? await safeListDirectory(at: inner.path, client: client) else { continue }
                if let detection = classify(
                    connectionID: connection.id,
                    atPath: inner.path,
                    entries: entries
                ) {
                    let enriched = await enrichWithLauncherVersions(
                        detection: detection,
                        entries: entries,
                        client: client
                    )
                    MoorLog.minecraft.info(
                        "Minecraft signals in second-level subfolder \(inner.path, privacy: .public)"
                    )
                    return enriched
                }
            }
        }

        MoorLog.minecraft.info(
            "No Minecraft signals at \(rootPath, privacy: .public) or any first/second-level subfolders"
        )
        return nil
    }

    /// Classifies a specific path without doing the subfolder walk. Used
    /// by the manual-folder picker UI to verify a user-entered path.
    public func classifyPath(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String,
        manuallySet: Bool = false
    ) async throws -> MinecraftDetection? {
        let entries = try await client.listDirectory(at: rootPath)
        guard var detection = classify(connectionID: connection.id, atPath: rootPath, entries: entries) else {
            return nil
        }
        detection = await enrichWithLauncherVersions(
            detection: detection,
            entries: entries,
            client: client
        )
        if manuallySet {
            detection = MinecraftDetection(
                connectionID: detection.connectionID,
                detectedAt: detection.detectedAt,
                engine: detection.engine,
                existingFolders: detection.existingFolders,
                rootPath: detection.rootPath,
                manuallySet: true,
                minecraftVersion: detection.minecraftVersion,
                loaderVersion: detection.loaderVersion
            )
        }
        return detection
    }

    // MARK: - Launcher-layout fallback

    /// Cap on run-script size. `run.sh` / `run.bat` are tiny wrappers
    /// (a handful of lines); 8 KB is an order of magnitude more than
    /// the real files and keeps us off pathological paths if something
    /// unexpected is sitting at that name.
    private static let runScriptByteCap = 8 * 1024

    /// Names to try when the root listing has MC signals but engine
    /// detection came up nil. Preference order mirrors modern defaults:
    /// NeoForge / Forge ship `run.sh` on Linux hosts and `run.bat` on
    /// Windows; other scripts (`start.sh`, `start.bat`) occasionally
    /// appear too but less consistently encode the library path.
    private static let runScriptCandidates: [String] = ["run.sh", "run.bat", "start.sh", "start.bat"]

    /// When engine classification missed (no `neoforge-*.jar` / `forge-*.jar`
    /// at root), read the Forge/NeoForge launcher script and parse the
    /// embedded library path to recover engine + MC + loader versions.
    /// Returns the detection unchanged if nothing parses — detection is a
    /// best-effort layer, so a missing engine stays missing rather than
    /// blocking the rest of the workflow.
    private func enrichWithLauncherVersions(
        detection: MinecraftDetection,
        entries: [RemoteFile],
        client: any RemoteFileClient
    ) async -> MinecraftDetection {
        // Nothing to fill in when the jar-name path already produced an engine.
        if detection.engine != nil, detection.minecraftVersion != nil {
            return detection
        }

        // Case-sensitive servers can hold both "Mods" and "mods"; keep the
        // first rather than trapping on the duplicate key.
        let lowercaseNames: [String: RemoteFile] = Dictionary(entries.map {
            ($0.name.lowercased(), $0)
        }, uniquingKeysWith: { first, _ in first })
        for candidate in Self.runScriptCandidates {
            guard let entry = lowercaseNames[candidate], !entry.isDirectory else { continue }
            let scriptPath = Self.joining(candidate, under: detection.rootPath)
            guard let text = await readSmallText(client: client, path: scriptPath, byteCap: Self.runScriptByteCap) else {
                continue
            }
            guard let parsed = RunScriptParser.parse(text) else { continue }
            MoorLog.minecraft.info(
                "Recovered engine \(parsed.engine.rawValue, privacy: .public) v\(parsed.loaderVersion ?? "?", privacy: .public) from \(candidate, privacy: .public)"
            )
            return MinecraftDetection(
                connectionID: detection.connectionID,
                detectedAt: detection.detectedAt,
                engine: parsed.engine,
                existingFolders: detection.existingFolders,
                rootPath: detection.rootPath,
                manuallySet: detection.manuallySet,
                minecraftVersion: detection.minecraftVersion ?? parsed.minecraftVersion,
                loaderVersion: detection.loaderVersion ?? parsed.loaderVersion
            )
        }
        return detection
    }

    /// Reads a small text file by streaming chunks until the byte cap is
    /// hit or the stream ends. Silently returns nil on any error — this
    /// is a best-effort path and detection must not fail because a file
    /// is unreadable or missing.
    private func readSmallText(
        client: any RemoteFileClient,
        path: String,
        byteCap: Int
    ) async -> String? {
        var accumulated = Data()
        accumulated.reserveCapacity(byteCap)
        do {
            let stream = client.readChunks(at: path, chunkSize: 4 * 1024)
            for try await chunk in stream {
                accumulated.append(chunk)
                if accumulated.count >= byteCap {
                    accumulated = accumulated.prefix(byteCap)
                    break
                }
            }
        } catch {
            MoorLog.minecraft.debug(
                "Launcher-script read failed at \(path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
        return String(data: accumulated, encoding: .utf8)
    }

    private static func joining(_ name: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(name)" }
        return "\(trimmed)/\(name)"
    }

    // MARK: - Helpers

    /// Orders candidate directories for scanning: preferred-name hits first,
    /// then everything else in listing order. Hidden dirs are filtered out.
    private func prioritizedCandidates(_ entries: [RemoteFile], limit: Int) -> [RemoteFile] {
        let dirs = entries.filter { $0.isDirectory && !$0.name.hasPrefix(".") }
        let preferred = dirs.filter { Self.preferredParentHints.contains($0.name.lowercased()) }
        let rest = dirs.filter { !Self.preferredParentHints.contains($0.name.lowercased()) }
        return Array((preferred + rest).prefix(limit))
    }

    /// Wraps `listDirectory` to log + swallow errors during the bounded
    /// subfolder walk. We don't want a permission denial on one random
    /// sibling folder to abort the whole detection pass.
    private func safeListDirectory(at path: String, client: any RemoteFileClient) async throws -> [RemoteFile] {
        do {
            return try await client.listDirectory(at: path)
        } catch {
            MoorLog.minecraft.debug(
                "Skipped folder \(path, privacy: .public) during detection walk: \(String(describing: error), privacy: .public)"
            )
            throw error
        }
    }

    // MARK: - Pure classifier over an already-fetched listing

    private func classify(
        connectionID: UUID,
        atPath path: String,
        entries: [RemoteFile]
    ) -> MinecraftDetection? {
        // Case-sensitive servers can hold both "Mods" and "mods"; keep the
        // first rather than trapping on the duplicate key.
        let nameToEntry: [String: RemoteFile] = Dictionary(entries.map {
            ($0.name.lowercased(), $0)
        }, uniquingKeysWith: { first, _ in first })

        var hits = 0
        var existing: Set<MinecraftDetection.MinecraftFolder> = []
        for signal in Self.signals {
            if let entry = nameToEntry[signal.name], entry.isDirectory == signal.isDirectory {
                hits += 1
                if let folder = signal.folder { existing.insert(folder) }
            }
        }

        guard hits >= Self.signalThreshold else { return nil }

        let allNames = entries.map(\.name)
        let directoryNames: Set<String> = Set(entries.filter(\.isDirectory).map { $0.name.lowercased() })
        let engine = EngineClassifier.classify(names: allNames, directoryNames: directoryNames)

        // Version extraction from jar filename. Runs only for engines whose
        // jar naming is constrained + documented; returns (nil, nil) for
        // Fabric and any engine we couldn't classify.
        let versions = ServerVersionExtractor.extract(engine: engine, filenames: allNames)

        return MinecraftDetection(
            connectionID: connectionID,
            detectedAt: Date(),
            engine: engine,
            existingFolders: existing,
            rootPath: path,
            minecraftVersion: versions.minecraftVersion,
            loaderVersion: versions.loaderVersion
        )
    }
}
