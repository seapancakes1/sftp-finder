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

    public static func filename(of path: String) -> String {
        let normalized = normalize(path)
        guard normalized != rootPath else { return rootPath }
        return String(normalized.split(separator: "/", omittingEmptySubsequences: true).last ?? "")
    }

    /// Collapses duplicate slashes, strips trailing slash (except root).
    public static func normalize(_ path: String) -> String {
        let stripped = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty { return rootPath }
        let prefixed = stripped.hasPrefix("/") ? stripped : "/" + stripped
        let collapsed = prefixed
            .split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
        return collapsed.isEmpty ? rootPath : "/" + collapsed
    }
}
