import Foundation
import ZIPFoundation

/// Reads `.mrpack` archives. `.mrpack` is a ZIP with `modrinth.index.json` at
/// the root plus optional `overrides/`, `server-overrides/`, and
/// `client-overrides/` directory trees.
///
/// Design: every operation opens the archive on demand rather than holding an
/// open `Archive` handle. Keeps the reader `Sendable` without `@unchecked`
/// and avoids file-descriptor lifetime entanglement with install
/// cancellation.
public struct MRPackReader: Sendable {
    public enum OverrideKind: Sendable {
        case overrides          // `overrides/`
        case serverOverrides    // `server-overrides/`
    }

    public struct OverrideEntry: Sendable, Hashable {
        public let kind: OverrideKind
        /// Path within the target install root (no `overrides/` prefix).
        public let relativePath: String
        /// Raw entry path inside the zip, used when re-opening to extract.
        public let entryPath: String
    }

    public init() {}

    // MARK: - Reading the manifest

    public func readIndex(from mrpackURL: URL) throws -> ModrinthIndex {
        let archive: Archive
        do {
            archive = try Archive(url: mrpackURL, accessMode: .read)
        } catch {
            throw MRPackError.readFailed("Could not open \(mrpackURL.lastPathComponent): \(error)")
        }
        guard let entry = archive["modrinth.index.json"] else {
            throw MRPackError.indexMissing
        }
        var data = Data()
        do {
            _ = try archive.extract(entry) { chunk in
                data.append(chunk)
            }
        } catch {
            throw MRPackError.readFailed("Could not read modrinth.index.json: \(error)")
        }
        do {
            return try JSONDecoder().decode(ModrinthIndex.self, from: data)
        } catch let mrPackError as MRPackError {
            throw mrPackError
        } catch {
            throw MRPackError.readFailed("Could not decode modrinth.index.json: \(error)")
        }
    }

    // MARK: - Overrides enumeration

    /// Enumerates every file entry under `overrides/` and `server-overrides/`.
    /// Each entry's relative path is validated by `PathSanitizer`; an unsafe
    /// path aborts the whole listing (don't partially install a pack that
    /// contains a `../`-escaping entry).
    ///
    /// `client-overrides/` is intentionally skipped — those files shouldn't
    /// land on a Minecraft server.
    public func listOverrides(from mrpackURL: URL) throws -> [OverrideEntry] {
        let archive: Archive
        do {
            archive = try Archive(url: mrpackURL, accessMode: .read)
        } catch {
            throw MRPackError.readFailed("Could not open \(mrpackURL.lastPathComponent): \(error)")
        }
        var result: [OverrideEntry] = []
        for entry in archive {
            guard entry.type == .file else { continue }
            let (kind, prefixCount): (OverrideKind, Int)
            if entry.path.hasPrefix("overrides/") {
                kind = .overrides
                prefixCount = "overrides/".count
            } else if entry.path.hasPrefix("server-overrides/") {
                kind = .serverOverrides
                prefixCount = "server-overrides/".count
            } else {
                continue
            }
            let relativePath = String(entry.path.dropFirst(prefixCount))
            if relativePath.isEmpty { continue }
            _ = try PathSanitizer.sanitize(relativePath)
            result.append(OverrideEntry(kind: kind, relativePath: relativePath, entryPath: entry.path))
        }
        return result
    }

    // MARK: - Extraction

    /// Extracts a single override entry to a local file URL, creating
    /// intermediate directories as needed.
    public func extract(
        _ override: OverrideEntry,
        from mrpackURL: URL,
        to destinationURL: URL
    ) throws {
        let archive: Archive
        do {
            archive = try Archive(url: mrpackURL, accessMode: .read)
        } catch {
            throw MRPackError.readFailed("Could not open \(mrpackURL.lastPathComponent): \(error)")
        }
        guard let entry = archive[override.entryPath] else {
            throw MRPackError.readFailed("Entry not found: \(override.entryPath)")
        }
        do {
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            _ = try archive.extract(entry, to: destinationURL)
        } catch {
            throw MRPackError.readFailed("Could not extract \(override.entryPath): \(error)")
        }
    }
}
