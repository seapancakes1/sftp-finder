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

    public func detect(
        connection: ServerConnection,
        client: any RemoteFileClient,
        rootPath: String
    ) async throws -> MinecraftDetection? {
        let entries = try await client.listDirectory(at: rootPath)
        let nameToEntry: [String: RemoteFile] = Dictionary(uniqueKeysWithValues: entries.map { ($0.name.lowercased(), $0) })

        var hits = 0
        var existing: Set<MinecraftDetection.MinecraftFolder> = []
        for signal in Self.signals {
            if let entry = nameToEntry[signal.name] {
                // Respect directory-vs-file expectation so a junk file named
                // "mods" doesn't falsely satisfy the heuristic.
                if entry.isDirectory == signal.isDirectory {
                    hits += 1
                    if let folder = signal.folder { existing.insert(folder) }
                }
            }
        }

        guard hits >= Self.signalThreshold else { return nil }

        let allNames = entries.map(\.name)
        let directoryNames: Set<String> = Set(entries.filter(\.isDirectory).map { $0.name.lowercased() })
        let engine = EngineClassifier.classify(names: allNames, directoryNames: directoryNames)

        return MinecraftDetection(
            connectionID: connection.id,
            detectedAt: Date(),
            engine: engine,
            existingFolders: existing,
            rootPath: rootPath
        )
    }
}
