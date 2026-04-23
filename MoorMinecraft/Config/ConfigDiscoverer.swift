import Foundation
import MoorCore

/// Flattened result of a filesystem walk, ready for the left-pane tree.
public struct ConfigTree: Sendable, Equatable {
    /// Root-level config files like `server.properties`, `paper-global.yml`.
    public let serverFiles: [ConfigFileRef]
    /// Per-plugin subtrees — one entry per directory under `plugins/`.
    public let plugins: [PluginBucket]
    /// Flat list of mod-config files discovered under `config/`. Each
    /// entry carries its full relative path so the UI can show the
    /// nested location while still rendering a single flat list.
    public let modConfigs: [ConfigFileRef]

    public struct PluginBucket: Sendable, Equatable, Identifiable {
        public let pluginName: String
        public let files: [ConfigFileRef]
        public var id: String { pluginName }
    }

    public init(
        serverFiles: [ConfigFileRef],
        plugins: [PluginBucket],
        modConfigs: [ConfigFileRef]
    ) {
        self.serverFiles = serverFiles
        self.plugins = plugins
        self.modConfigs = modConfigs
    }

    public var isEmpty: Bool {
        serverFiles.isEmpty && plugins.isEmpty && modConfigs.isEmpty
    }
}

/// One discovered config file. `format` is inferred from the filename;
/// the parser may later downgrade to `.unknown` when it sees exotic
/// syntax, but the discoverer's job stops at classification.
public struct ConfigFileRef: Sendable, Equatable, Hashable, Identifiable {
    public let path: String
    public let name: String
    /// Path relative to the bucket root (server/plugin/mod-config) used
    /// for display labels. Equals `name` for flat buckets.
    public let displayName: String
    public let size: Int64
    public let format: ConfigFormat

    public var id: String { path }
}

/// Walks the server filesystem (rooted at the Minecraft install) and
/// builds a `ConfigTree`. Depth-capped at 3 under `config/` to bound
/// work on deep modpacks; concurrency-bounded at 4 parallel listings
/// so the SFTP actor doesn't get dogpiled.
public actor ConfigDiscoverer {
    /// File extensions + well-known bare names that count as config
    /// files. Kept lowercase; match is case-insensitive.
    public static let recognizedExtensions: Set<String> = [
        "properties", "yml", "yaml", "toml", "json", "json5"
    ]
    public static let recognizedBasenames: Set<String> = ["eula.txt"]
    /// Cap depth under `config/`. 3 covers every real-world mod-config
    /// layout I've seen while preventing pathological walks.
    public static let modConfigDepthCap: Int = 3
    /// Concurrency limit per walk pass.
    public static let listConcurrency: Int = 4

    public init() {}

    public func discover(
        rootPath: String,
        existingFolders: Set<MinecraftDetection.MinecraftFolder>,
        client: any RemoteFileClient
    ) async -> ConfigTree {
        async let server = discoverServerFiles(rootPath: rootPath, client: client)
        async let plugins = existingFolders.contains(.plugins)
            ? discoverPluginBuckets(rootPath: rootPath, client: client)
            : []
        async let mods = existingFolders.contains(.config)
            ? discoverModConfigs(rootPath: rootPath, client: client)
            : []
        return await ConfigTree(
            serverFiles: server,
            plugins: plugins,
            modConfigs: mods
        )
    }

    // MARK: - Server root

    private func discoverServerFiles(
        rootPath: String,
        client: any RemoteFileClient
    ) async -> [ConfigFileRef] {
        guard let entries = try? await client.listDirectory(at: rootPath) else { return [] }
        let files = entries
            .filter { !$0.isDirectory && isRecognizedConfigFilename($0.name) }
            .map { makeRef(from: $0, displayName: $0.name) }
        return sortRefs(files)
    }

    // MARK: - plugins/ (one bucket per plugin directory)

    private func discoverPluginBuckets(
        rootPath: String,
        client: any RemoteFileClient
    ) async -> [ConfigTree.PluginBucket] {
        let pluginsPath = join("plugins", under: rootPath)
        guard let entries = try? await client.listDirectory(at: pluginsPath) else { return [] }
        let pluginDirs = entries
            .filter { $0.isDirectory && !$0.name.hasPrefix(".") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var buckets: [ConfigTree.PluginBucket] = []
        var iter = pluginDirs.makeIterator()
        await withTaskGroup(of: (String, [ConfigFileRef]).self) { group in
            let initial = min(Self.listConcurrency, pluginDirs.count)
            for _ in 0..<initial {
                if let dir = iter.next() {
                    group.addTask { await self.listPluginConfigs(dirPath: dir.path, client: client, pluginName: dir.name) }
                }
            }
            while let (name, files) = await group.next() {
                if !files.isEmpty {
                    buckets.append(ConfigTree.PluginBucket(pluginName: name, files: files))
                }
                if let dir = iter.next() {
                    group.addTask { await self.listPluginConfigs(dirPath: dir.path, client: client, pluginName: dir.name) }
                }
            }
        }
        return buckets.sorted {
            $0.pluginName.localizedStandardCompare($1.pluginName) == .orderedAscending
        }
    }

    private func listPluginConfigs(
        dirPath: String,
        client: any RemoteFileClient,
        pluginName: String
    ) async -> (String, [ConfigFileRef]) {
        guard let entries = try? await client.listDirectory(at: dirPath) else {
            return (pluginName, [])
        }
        let refs = entries
            .filter { !$0.isDirectory && isRecognizedConfigFilename($0.name) }
            .map { makeRef(from: $0, displayName: $0.name) }
        return (pluginName, sortRefs(refs))
    }

    // MARK: - config/ (mod configs — depth-capped recursive walk)

    private func discoverModConfigs(
        rootPath: String,
        client: any RemoteFileClient
    ) async -> [ConfigFileRef] {
        let configRoot = join("config", under: rootPath)
        return await walk(
            path: configRoot,
            client: client,
            relativePrefix: "",
            depthRemaining: Self.modConfigDepthCap
        )
    }

    private func walk(
        path: String,
        client: any RemoteFileClient,
        relativePrefix: String,
        depthRemaining: Int
    ) async -> [ConfigFileRef] {
        guard depthRemaining > 0 else { return [] }
        guard let entries = try? await client.listDirectory(at: path) else { return [] }
        var results: [ConfigFileRef] = []
        var subdirs: [RemoteFile] = []
        for entry in entries {
            if entry.isDirectory {
                if entry.name.hasPrefix(".") { continue }
                // Never descend into world dirs (also protected paths).
                let lower = entry.name.lowercased()
                if lower == "world" || lower == "world_nether" || lower == "world_the_end" {
                    continue
                }
                subdirs.append(entry)
            } else if isRecognizedConfigFilename(entry.name) {
                let display = relativePrefix.isEmpty
                    ? entry.name
                    : "\(relativePrefix)/\(entry.name)"
                results.append(makeRef(from: entry, displayName: display))
            }
        }
        // Recurse with concurrency cap.
        var iter = subdirs.makeIterator()
        await withTaskGroup(of: [ConfigFileRef].self) { group in
            let initial = min(Self.listConcurrency, subdirs.count)
            for _ in 0..<initial {
                if let sub = iter.next() {
                    let nextPrefix = relativePrefix.isEmpty
                        ? sub.name
                        : "\(relativePrefix)/\(sub.name)"
                    group.addTask {
                        await self.walk(
                            path: sub.path,
                            client: client,
                            relativePrefix: nextPrefix,
                            depthRemaining: depthRemaining - 1
                        )
                    }
                }
            }
            while let nested = await group.next() {
                results.append(contentsOf: nested)
                if let sub = iter.next() {
                    let nextPrefix = relativePrefix.isEmpty
                        ? sub.name
                        : "\(relativePrefix)/\(sub.name)"
                    group.addTask {
                        await self.walk(
                            path: sub.path,
                            client: client,
                            relativePrefix: nextPrefix,
                            depthRemaining: depthRemaining - 1
                        )
                    }
                }
            }
        }
        return sortRefs(results)
    }

    // MARK: - Helpers

    private func isRecognizedConfigFilename(_ name: String) -> Bool {
        let lower = name.lowercased()
        if Self.recognizedBasenames.contains(lower) { return true }
        guard let dot = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        return Self.recognizedExtensions.contains(ext)
    }

    private func makeRef(from entry: RemoteFile, displayName: String) -> ConfigFileRef {
        ConfigFileRef(
            path: entry.path,
            name: entry.name,
            displayName: displayName,
            size: entry.size,
            format: ConfigFormat.forFilename(entry.name)
        )
    }

    private func sortRefs(_ refs: [ConfigFileRef]) -> [ConfigFileRef] {
        refs.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private func join(_ relative: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(relative)" }
        return "\(trimmed)/\(relative)"
    }
}
