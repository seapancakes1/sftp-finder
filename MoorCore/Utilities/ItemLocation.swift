import Foundation
import FileProvider

/// Identifies what a File Provider item points to inside the single Moor domain.
///
/// Since we host multiple servers under one umbrella domain, item identifiers
/// encode both the server UUID and the remote POSIX path. Layout:
///
///   .rootContainer                 → .moorRoot        (list of servers)
///   "server:<UUID>"                → .serverRoot(id)  (that server's root)
///   "item:<UUID>:<absolute path>"  → .file(id, path)
///
/// Server UUIDs are 36 chars, fixed width, so splitting on the positional colon
/// is unambiguous even if the remote path itself contains ":".
public enum ItemLocation: Equatable, Hashable, Sendable {
    case moorRoot
    case serverRoot(serverID: UUID)
    case file(serverID: UUID, path: String)

    private static let serverPrefix = "server:"
    private static let filePrefix = "item:"

    public var identifier: NSFileProviderItemIdentifier {
        switch self {
        case .moorRoot:
            return .rootContainer
        case .serverRoot(let id):
            return NSFileProviderItemIdentifier(rawValue: "\(Self.serverPrefix)\(id.uuidString)")
        case .file(let id, let path):
            let normalized = RemotePath.normalize(path)
            return NSFileProviderItemIdentifier(rawValue: "\(Self.filePrefix)\(id.uuidString):\(normalized)")
        }
    }

    public static func decode(_ identifier: NSFileProviderItemIdentifier) -> ItemLocation? {
        if identifier == .rootContainer || identifier == .workingSet {
            return .moorRoot
        }
        let raw = identifier.rawValue
        if raw.hasPrefix(serverPrefix) {
            let uuidString = String(raw.dropFirst(serverPrefix.count))
            if let uuid = UUID(uuidString: uuidString) {
                return .serverRoot(serverID: uuid)
            }
            return nil
        }
        if raw.hasPrefix(filePrefix) {
            let body = raw.dropFirst(filePrefix.count)
            // UUID is 36 chars, followed by `:`, followed by path.
            guard body.count > 37 else { return nil }
            let uuidEnd = body.index(body.startIndex, offsetBy: 36)
            let separatorIdx = body.index(after: uuidEnd)
            let uuidString = String(body[body.startIndex..<uuidEnd])
            guard body[uuidEnd] == ":",
                  let uuid = UUID(uuidString: uuidString) else { return nil }
            let path = String(body[separatorIdx...])
            return .file(serverID: uuid, path: path)
        }
        return nil
    }

    public var serverID: UUID? {
        switch self {
        case .moorRoot: return nil
        case .serverRoot(let id), .file(let id, _): return id
        }
    }
}
