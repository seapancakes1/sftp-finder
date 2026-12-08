import Foundation

/// A File Provider–agnostic description of one item, produced by
/// `SyncEngine` and turned into an `NSFileProviderItem` by the extension.
/// Keeping it a plain value lets the whole engine run under unit tests.
public struct SyncItem: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case root
        case serverFolder
        case directory
        case file
        /// A symlink whose target couldn't be resolved. It's exposed as an
        /// empty read-only file.
        case brokenLink
    }

    /// The badge Finder shows on a server folder. A server that works
    /// shows none, so a problem stands out.
    public enum Decoration: String, Hashable, Sendable {
        case offline
        case signInProblem
    }

    public struct Capabilities: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let read = Capabilities(rawValue: 1 << 0)
        public static let write = Capabilities(rawValue: 1 << 1)
        public static let rename = Capabilities(rawValue: 1 << 2)
        public static let reparent = Capabilities(rawValue: 1 << 3)
        public static let delete = Capabilities(rawValue: 1 << 4)
        public static let addSubItems = Capabilities(rawValue: 1 << 5)
        public static let enumerate = Capabilities(rawValue: 1 << 6)
        public static let evict = Capabilities(rawValue: 1 << 7)
    }

    public let id: SyncItemID
    public let parentID: SyncItemID
    public let filename: String
    public let kind: Kind
    public let size: Int64?
    public let modifiedAt: Date?
    public let permissions: UInt16?
    public let capabilities: Capabilities
    /// Set on server folders (and a `single` domain's root) only. Finder
    /// shows it as a badge, and the extension passes it down to everything
    /// in the server for context-menu actions and alerts.
    public let serverHealth: ServerSyncStatus.Health?
    /// Changes iff the bytes of the file changed on the server.
    public let contentVersion: Data
    /// Changes iff anything Finder displays about the item changed.
    public let metadataVersion: Data

    public var decoration: Decoration? {
        switch serverHealth {
        case .offline: return .offline
        case .signInProblem: return .signInProblem
        case .connected, .unknown, nil: return nil
        }
    }

    public var isContainer: Bool {
        switch kind {
        case .root, .serverFolder, .directory: return true
        case .file, .brokenLink: return false
        }
    }
}

extension SyncItem {
    /// Versions derive only from server-observable state, never from local
    /// clocks or counters. So the version the extension returns after its own
    /// upload equals what the next poll observes, and no spurious re-download
    /// follows (a v1 bug: it stamped `Date()` on uploaded items).
    static func contentVersion(kind: Kind, size: Int64?, modifiedAt: Date?) -> Data {
        switch kind {
        case .file:
            let seconds = modifiedAt.map { Int64($0.timeIntervalSince1970.rounded()) } ?? -1
            return Data("f:\(size ?? -1):\(seconds)".utf8)
        case .brokenLink:
            return Data("l".utf8)
        case .root, .serverFolder, .directory:
            return Data("d".utf8)
        }
    }

    static func metadataVersion(
        filename: String,
        parentID: SyncItemID,
        kind: Kind,
        permissions: UInt16?,
        serverHealth: ServerSyncStatus.Health?
    ) -> Data {
        let perms = permissions.map { String($0, radix: 8) } ?? "-"
        return Data("\(filename)\u{1F}\(parentID.rawValue)\u{1F}\(kind)\u{1F}\(perms)\u{1F}\(serverHealth?.rawValue ?? "-")".utf8)
    }
}
