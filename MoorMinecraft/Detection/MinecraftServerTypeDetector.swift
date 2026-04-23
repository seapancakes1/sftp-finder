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

    /// Tries to classify the configured root first; if it doesn't hit the
    /// threshold, peeks into each first-level subdirectory and returns the
    /// first match. This handles hosts where `defaultRemotePath` points at a
    /// home/container directory and the actual Minecraft instance lives in a
    /// subfolder like `minecraft/`, `server/`, or `servers/survival/`.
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
        let rootEntries = try await client.listDirectory(at: rootPath)
        if let detection = classify(connectionID: connection.id, atPath: rootPath, entries: rootEntries) {
            MoorLog.minecraft.info(
                "Minecraft signals at root \(rootPath, privacy: .public)"
            )
            return detection
        }

        // Subfolder fallback. Iterate directories in listDirectory order
        // (typically alphabetical on SFTP), capped to avoid scanning giant
        // homedirs. Skip hidden directories.
        let candidates = rootEntries
            .filter { $0.isDirectory && !$0.name.hasPrefix(".") }
            .prefix(Self.subfolderScanLimit)

        for candidate in candidates {
            do {
                let entries = try await client.listDirectory(at: candidate.path)
                if let detection = classify(
                    connectionID: connection.id,
                    atPath: candidate.path,
                    entries: entries
                ) {
                    MoorLog.minecraft.info(
                        "Minecraft signals in subfolder \(candidate.path, privacy: .public)"
                    )
                    return detection
                }
            } catch {
                // Permission-denied / unreadable subfolder — skip and continue.
                MoorLog.minecraft.debug(
                    "Skipped subfolder \(candidate.path, privacy: .public) during fallback: \(String(describing: error), privacy: .public)"
                )
                continue
            }
        }

        MoorLog.minecraft.info(
            "No Minecraft signals at \(rootPath, privacy: .public) or any of its first-level subfolders"
        )
        return nil
    }

    // MARK: - Pure classifier over an already-fetched listing

    private func classify(
        connectionID: UUID,
        atPath path: String,
        entries: [RemoteFile]
    ) -> MinecraftDetection? {
        let nameToEntry: [String: RemoteFile] = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.name.lowercased(), $0)
        })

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

        return MinecraftDetection(
            connectionID: connectionID,
            detectedAt: Date(),
            engine: engine,
            existingFolders: existing,
            rootPath: path
        )
    }
}
