import Foundation

/// Pure helpers for remote POSIX paths.
public enum RemotePath {
    public static let rootPath = "/"

    public static func parent(of path: String) -> String {
        let normalized = normalize(path)
        if normalized == rootPath { return rootPath }
        var components = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return rootPath }
        _ = components.popLast()
        return components.isEmpty ? rootPath : "/" + components.joined(separator: "/")
    }

    public static func appending(_ name: String, to parent: String) -> String {
        let trimmedName = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parentNormalized = normalize(parent)
        if parentNormalized == rootPath {
            return "/" + trimmedName
        }
        return parentNormalized + "/" + trimmedName
    }

    /// For paths a person typed (a connection's root folder, a CLI
    /// argument): surrounding whitespace is a typo there, not a name.
    public static func normalizeUserInput(_ path: String) -> String {
        normalize(path.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func filename(of path: String) -> String {
        let normalized = normalize(path)
        guard normalized != rootPath else { return rootPath }
        return String(normalized.split(separator: "/", omittingEmptySubsequences: true).last ?? "")
    }

    /// Where a symlink's `target` points when the link sits in `directory`:
    /// relative targets start from `directory`, and "." and ".." are
    /// applied (".." at the root stays at the root). Only for link targets:
    /// `normalize` deliberately leaves ".." alone.
    public static func resolve(_ target: String, against directory: String) -> String {
        var components = target.hasPrefix("/")
            ? []
            : normalize(directory).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for piece in target.split(separator: "/", omittingEmptySubsequences: true) {
            switch piece {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(String(piece))
            }
        }
        return components.isEmpty ? rootPath : "/" + components.joined(separator: "/")
    }

    /// Collapses duplicate slashes, strips trailing slash (except root).
    /// Never trims whitespace: "a " and " " are real names on a server, and
    /// trimming would make them name a sibling or the parent.
    public static func normalize(_ path: String) -> String {
        if path.isEmpty { return rootPath }
        let prefixed = path.hasPrefix("/") ? path : "/" + path
        let collapsed = prefixed
            .split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
        return collapsed.isEmpty ? rootPath : "/" + collapsed
    }
}
