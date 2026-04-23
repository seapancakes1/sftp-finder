import Foundation
import ZIPFoundation

/// Extracts mod metadata from a local `.jar` file. A jar is a zip, so we
/// open it with ZIPFoundation (already a MoorMinecraft dep from M3) and pull
/// out any of:
/// - `fabric.mod.json` at root → `JarMetadata.Loader.fabric`
/// - `META-INF/neoforge.mods.toml` → `JarMetadata.Loader.neoforge` (checked
///   before Forge because neoforge mods usually ship the Forge file too as
///   a compatibility shim)
/// - `META-INF/mods.toml` → `JarMetadata.Loader.forge`
///
/// Returns `.unknown` loader when none are present — treated by the detector
/// as "no signal" from the local-metadata strategy.
public struct JarInspector: Sendable {
    /// Classifies a dropped jar as a Minecraft mod, a Bukkit/Paper
    /// plugin, or both (rare: Sinytra-style hybrids, or jars shipping
    /// both manifests as cross-ecosystem shims). Drives the drop-router's
    /// mods-vs-plugins folder routing.
    public enum JarKind: Sendable, Equatable {
        case mod
        case plugin
        case hybrid
        case unknown
    }

    public init() {}

    /// Peeks a jar's root-level manifests and returns a coarse kind.
    /// Plugin signals: `plugin.yml`, `paper-plugin.yml` at the jar root
    /// (Bukkit/Paper's canonical locations). Mod signals: the same
    /// manifests the full `inspect(jar:)` method reads. No file I/O
    /// beyond the single archive open.
    public func inspectKind(jar url: URL) -> JarKind {
        guard let archive = try? Archive(url: url, accessMode: .read) else {
            return .unknown
        }
        let hasPluginYml = archive["plugin.yml"] != nil
            || archive["paper-plugin.yml"] != nil
        let hasModManifest = archive["fabric.mod.json"] != nil
            || archive["META-INF/mods.toml"] != nil
            || archive["META-INF/neoforge.mods.toml"] != nil
        switch (hasPluginYml, hasModManifest) {
        case (true, true):   return .hybrid
        case (true, false):  return .plugin
        case (false, true):  return .mod
        case (false, false): return .unknown
        }
    }

    public func inspect(jar url: URL) throws -> JarMetadata {
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw JarInspectorError.openFailed("Could not open \(url.lastPathComponent): \(error)")
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let filename = url.lastPathComponent

        // Check NeoForge before Forge.
        if let entry = archive["META-INF/neoforge.mods.toml"] {
            let result = try readToml(archive: archive, entry: entry)
            return JarMetadata(
                loader: .neoforge,
                forgeSide: result.side,
                forgeModIDs: result.modIds,
                filename: filename,
                fileSize: fileSize
            )
        }

        if let entry = archive["META-INF/mods.toml"] {
            let result = try readToml(archive: archive, entry: entry)
            return JarMetadata(
                loader: .forge,
                forgeSide: result.side,
                forgeModIDs: result.modIds,
                filename: filename,
                fileSize: fileSize
            )
        }

        if let entry = archive["fabric.mod.json"] {
            let manifest = try readFabricManifest(archive: archive, entry: entry)
            return JarMetadata(
                loader: .fabric,
                fabricEnvironment: manifest.environment,
                fabricModIDs: manifest.id.map { [$0] } ?? [],
                filename: filename,
                fileSize: fileSize
            )
        }

        return JarMetadata(loader: .unknown, filename: filename, fileSize: fileSize)
    }

    // MARK: - Readers

    private func readFabricManifest(archive: Archive, entry: Entry) throws -> FabricModManifest {
        var data = Data()
        do {
            _ = try archive.extract(entry) { data.append($0) }
        } catch {
            throw JarInspectorError.readFailed("Could not read fabric.mod.json: \(error)")
        }
        do {
            return try JSONDecoder().decode(FabricModManifest.self, from: data)
        } catch {
            // Some mods ship slightly-malformed JSON (comments, trailing
            // commas) that JSONDecoder refuses. Fall back to an empty
            // manifest rather than poisoning the whole scan.
            return FabricModManifest(schemaVersion: nil, id: nil, version: nil, environment: nil)
        }
    }

    private func readToml(archive: Archive, entry: Entry) throws -> ModsTomlScanner.Result {
        var data = Data()
        do {
            _ = try archive.extract(entry) { data.append($0) }
        } catch {
            throw JarInspectorError.readFailed("Could not read toml: \(error)")
        }
        let contents = String(data: data, encoding: .utf8) ?? ""
        return ModsTomlScanner.scan(contents)
    }
}
