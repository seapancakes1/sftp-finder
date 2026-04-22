import Foundation
import FileProvider

/// Pure-function helpers that translate between remote POSIX paths and
/// `NSFileProviderItemIdentifier`. Path-based identifiers are the simplest scheme
/// for an SFTP-backed provider; rename/move returns a new identifier rather than
/// maintaining a UUID map.
public enum RemotePath {
    public static let rootPath = "/"

    public static func identifier(for path: String) -> NSFileProviderItemIdentifier {
        let normalized = normalize(path)
        if normalized == rootPath {
            return .rootContainer
        }
        return NSFileProviderItemIdentifier(rawValue: normalized)
    }

    public static func path(from identifier: NSFileProviderItemIdentifier, rootPath: String) -> String {
        if identifier == .rootContainer || identifier == .workingSet {
            return normalize(rootPath)
        }
        return identifier.rawValue
    }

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
