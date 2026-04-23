import Foundation
import ZIPFoundation
import MoorCore

/// Recognizes drops that are one or more `.jar` files — loose jars, a folder
/// containing jars at its top level, or a zip containing jars at root. The
/// handler expands whatever it can locally (unzipping into a per-drop temp
/// directory, recursing one level into folders) and produces a flat list of
/// jar URLs for the uploading sheet.
///
/// Why this flavor of "scope":
/// - loose `.jar` files: the natural case when a user drags mods they
///   downloaded individually.
/// - folder of jars: same case, but batched into a dir.
/// - zip of jars at root: matches how Modrinth/CurseForge "raw mod bundles"
///   ship when they aren't `.mrpack`-formatted.
///
/// Out of scope: nested folders, mixed-content zips, zips with a single
/// top-level subdir (handlers for those can come later).
public struct JarsDropHandler: Sendable {
    public init() {}

    public func canHandle(fileURLs: [URL]) -> Bool {
        // Accept if EVERY source URL is one of:
        //   1. a `.jar` file
        //   2. a folder that contains at least one `.jar` at its top level
        //   3. a `.zip` that contains at least one `.jar` at its root
        guard !fileURLs.isEmpty else { return false }
        // Reject `.mrpack` — the modpack handler has priority for that.
        if fileURLs.contains(where: { $0.pathExtension.lowercased() == "mrpack" }) {
            return false
        }
        for url in fileURLs {
            if !looksLikeJarSource(url) { return false }
        }
        return true
    }

    public func resolve(fileURLs: [URL], connection: ServerConnection) -> ConnectionDropAction? {
        guard canHandle(fileURLs: fileURLs) else { return nil }
        let target = inferTarget(fileURLs: fileURLs, connection: connection)
        return ConnectionDropAction(
            kind: .uploadJars(sourceURLs: fileURLs, target: target, connectionID: connection.id)
        )
    }

    /// Decides whether a drop should land in `mods/` or `plugins/` using
    /// two signals:
    ///
    /// 1. **Per-jar manifest sniff** on loose `.jar` drops only. A jar
    ///    carrying `plugin.yml` / `paper-plugin.yml` is a plugin; one
    ///    carrying `fabric.mod.json` / `mods.toml` is a mod. When all
    ///    sniffed jars agree, that wins.
    /// 2. **Server folder fallback** via the cached `MinecraftDetection`:
    ///    if the drop is ambiguous or came from a folder/zip we won't
    ///    expand here, and the server only has `plugins/` (pure Paper),
    ///    route to plugins; otherwise default to `mods/`.
    ///
    /// Mixed drops (some mods + some plugins) default to the majority;
    /// on a tie, `mods/` wins because a plugins-only server will have
    /// created `plugins/` already and we don't want to accidentally
    /// materialize a `mods/` folder on a Paper-only server unless we
    /// have to.
    func inferTarget(fileURLs: [URL], connection: ServerConnection) -> JarTarget {
        let serverFolders = cachedMinecraftFolders(connection: connection)
        let pureLooseDrop = fileURLs.allSatisfy { $0.pathExtension.lowercased() == "jar" }

        if pureLooseDrop {
            let inspector = JarInspector()
            var modCount = 0
            var pluginCount = 0
            for url in fileURLs {
                switch inspector.inspectKind(jar: url) {
                case .mod:     modCount += 1
                case .plugin:  pluginCount += 1
                case .hybrid:  modCount += 1; pluginCount += 1
                case .unknown: break
                }
            }
            if pluginCount > 0 && modCount == 0 { return .plugins }
            if modCount > 0 && pluginCount == 0 { return .mods }
            if pluginCount > modCount { return .plugins }
            if modCount > pluginCount { return .mods }
        }

        // Ambiguous (all-unknown, mixed tie, or folder/zip drop) — fall
        // back to server-folder presence.
        if let folders = serverFolders {
            let hasMods = folders.contains(MinecraftDetection.MinecraftFolder.mods.rawValue)
            let hasPlugins = folders.contains(MinecraftDetection.MinecraftFolder.plugins.rawValue)
            if hasPlugins && !hasMods { return .plugins }
        }
        return .mods
    }

    /// Reads the cached `MinecraftDetection.existingFolders` for the
    /// target connection via `PluginStateStore`, returning the folder
    /// raw-value set. Nil when no detection is cached — caller should
    /// default to `.mods` in that case. Kept as `[String]` so this
    /// helper stays testable without importing the enum into fakes.
    private func cachedMinecraftFolders(connection: ServerConnection) -> Set<String>? {
        let store = PluginStateStore()
        guard let detection = store.read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: connection.id
        ) else { return nil }
        return Set(detection.existingFolders.map(\.rawValue))
    }

    /// Expands a set of drop sources (possibly mixed folders / zips / loose
    /// jars) into a flat list of local `.jar` URLs ready to be scanned +
    /// uploaded. Caller owns the URLs and any per-drop temp directory this
    /// method creates (via `tempRoot`); passing a predictable tempRoot makes
    /// cleanup easy at sheet dismiss.
    public func expandToJarURLs(sources: [URL], tempRoot: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        var jars: [URL] = []
        for source in sources {
            let ext = source.pathExtension.lowercased()
            if ext == "jar" {
                jars.append(source)
            } else if ext == "zip" {
                jars.append(contentsOf: try extractJars(fromZip: source, into: tempRoot))
            } else {
                jars.append(contentsOf: try jarsAtTopLevel(of: source))
            }
        }
        return jars
    }

    // MARK: - Helpers

    private func looksLikeJarSource(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "jar" { return true }
        if ext == "zip" {
            return zipContainsTopLevelJar(url)
        }
        // Folder case — accept if it exists and has at least one .jar at top level.
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
            return false
        }
        return contents.contains { $0.pathExtension.lowercased() == "jar" }
    }

    private func zipContainsTopLevelJar(_ url: URL) -> Bool {
        guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
        for entry in archive {
            guard entry.type == .file else { continue }
            // Top-level = no "/" in path.
            if !entry.path.contains("/") && entry.path.lowercased().hasSuffix(".jar") {
                return true
            }
        }
        return false
    }

    private func jarsAtTopLevel(of folderURL: URL) throws -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []
        let contents = try fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        for url in contents where url.pathExtension.lowercased() == "jar" {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                results.append(url)
            }
        }
        return results
    }

    private func extractJars(fromZip zipURL: URL, into tempRoot: URL) throws -> [URL] {
        let archive = try Archive(url: zipURL, accessMode: .read)
        let outDir = tempRoot.appendingPathComponent("jars-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        var results: [URL] = []
        for entry in archive {
            guard entry.type == .file else { continue }
            guard !entry.path.contains("/"), entry.path.lowercased().hasSuffix(".jar") else { continue }
            let dest = outDir.appendingPathComponent(entry.path)
            _ = try archive.extract(entry, to: dest)
            results.append(dest)
        }
        return results
    }
}
