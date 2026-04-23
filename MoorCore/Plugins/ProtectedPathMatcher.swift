import Foundation

/// Pure-function matching for protected paths. Both the main app and the
/// File Provider extension use this to decide whether a delete target falls
/// under protection, so the semantics stay identical on both sides.
///
/// A protected path matches a delete target iff:
///   - the target is the protected path itself (exact match, case-insensitive
///     for the last component to play nicely with SFTP servers that fold case),
///     OR
///   - the target is an ancestor of the protected path (deleting the target
///     would remove the protected content as a side effect).
///
/// Deletes of *descendants* of a protected path are NOT matched — users
/// legitimately prune files inside `world/` (e.g. stale region files) and
/// blocking those would be painful. Only the protected folder itself and
/// anything containing it triggers the guard.
public enum ProtectedPathMatcher {
    /// Returns the first `ProtectedPath` that guards `deletePath`, or nil.
    public static func match(
        deletePath: String,
        against protected: [ProtectedPath]
    ) -> ProtectedPath? {
        let normalizedDelete = normalize(deletePath)
        for candidate in protected {
            let normalizedProtected = normalize(candidate.path)
            if isEqualOrAncestor(ancestor: normalizedDelete, descendantOrSelf: normalizedProtected) {
                return candidate
            }
        }
        return nil
    }

    /// True if `ancestor` is equal to or a strict ancestor of `descendantOrSelf`.
    /// Both inputs must be normalized first.
    static func isEqualOrAncestor(ancestor: String, descendantOrSelf: String) -> Bool {
        if ancestor.caseInsensitiveCompare(descendantOrSelf) == .orderedSame { return true }
        // Ancestor match: `/foo` is ancestor of `/foo/bar` but NOT `/foobar`.
        let prefix = ancestor.hasSuffix("/") ? ancestor : ancestor + "/"
        return descendantOrSelf.lowercased().hasPrefix(prefix.lowercased())
    }

    /// Canonicalizes a remote POSIX path for comparison:
    /// - trims whitespace
    /// - ensures leading `/`
    /// - collapses repeated `/`
    /// - strips trailing `/` (except for the root itself)
    static func normalize(_ path: String) -> String {
        var result = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty { return "/" }
        if !result.hasPrefix("/") { result = "/" + result }
        while result.contains("//") {
            result = result.replacingOccurrences(of: "//", with: "/")
        }
        if result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
