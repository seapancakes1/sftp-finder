import Foundation

/// Pure-function guard against path-traversal in `.mrpack` file entries.
///
/// The Modrinth format spec explicitly disallows `..` components and absolute
/// paths in the `path` field of file entries. We enforce the same rule on
/// override-folder entries we read out of the zip. The goal is that a
/// malicious or malformed pack can never cause Moor to write outside the
/// intended install root.
///
/// Accepted: forward-slash-separated relative paths, e.g. `mods/sodium.jar`,
/// `config/foo/bar.json`.
///
/// Rejected:
/// - absolute paths (`/...`)
/// - `..` as any path component (`../x`, `a/../b`, `a/..`)
/// - Windows-style drive prefixes (`C:\...`)
/// - empty paths
/// - paths containing null bytes or other control characters
/// - paths with literal backslash components — we require POSIX separators
public enum PathSanitizer {
    public static func sanitize(_ path: String) throws -> String {
        if path.isEmpty { throw MRPackError.unsafePath(path) }
        if path.contains("\0") { throw MRPackError.unsafePath(path) }
        if path.contains("\\") { throw MRPackError.unsafePath(path) }
        if path.hasPrefix("/") { throw MRPackError.unsafePath(path) }
        // Windows drive letter like "C:" or "C:/"
        if path.count >= 2, let second = path.dropFirst().first, second == ":" {
            throw MRPackError.unsafePath(path)
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty { throw MRPackError.unsafePath(path) }
            if component == ".." { throw MRPackError.unsafePath(path) }
            if component.contains(where: { $0.asciiValue.map { $0 < 0x20 } ?? false }) {
                throw MRPackError.unsafePath(path)
            }
        }
        return path
    }

    /// True when `path` is safe. Convenience for callers that want a bool
    /// without catching.
    public static func isSafe(_ path: String) -> Bool {
        (try? sanitize(path)) != nil
    }
}
