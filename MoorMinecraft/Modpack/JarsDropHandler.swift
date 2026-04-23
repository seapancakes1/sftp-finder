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
        return ConnectionDropAction(kind: .uploadJars(sourceURLs: fileURLs, connectionID: connection.id))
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
