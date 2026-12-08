import Foundation

/// Failures the sync engine reports to the File Provider adapter. Each case
/// maps to exactly one `NSFileProviderError` or Cocoa error code there; the
/// mapping is what decides whether the system retries, backs off or gives up,
/// so every case must stay deliberate.
public enum SyncError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The item no longer exists (or never did).
    case noSuchItem
    /// Another item already has that name in the target folder.
    case filenameCollision
    /// Non-recursive delete of a non-empty folder.
    case directoryNotEmpty
    /// The deletion was refused; the system re-creates the item locally.
    case deletionRejected(reason: String?)
    /// Keep the item on this Mac and never sync it (e.g. `.DS_Store`).
    case excludedFromSync
    /// The server can't be reached. The system backs off until we call
    /// `signalErrorResolved`, which the engine does on reconnect.
    case serverUnreachable(String)
    /// Credentials were rejected or the host key changed.
    case notAuthenticated(String)
    case permissionDenied(String)
    case noSpace(String)
    case syncAnchorExpired
    case cancelled
    case unsupported(String)
    case other(String)

    public init(_ remote: RemoteError) {
        switch remote {
        case .notFound, .wrongKind:
            self = .noSuchItem
        case .alreadyExists:
            self = .filenameCollision
        case .notEmpty:
            self = .directoryNotEmpty
        case .permissionDenied(let path):
            self = .permissionDenied(path)
        case .noSpace(let path):
            self = .noSpace(path)
        case .connectionLost, .timedOut, .unreachable:
            self = .serverUnreachable(remote.description)
        case .authenticationFailed, .hostKeyMismatch:
            self = .notAuthenticated(remote.description)
        case .cancelled:
            self = .cancelled
        case .other(let message):
            self = .other(message)
        }
    }

    /// Normalizes anything thrown inside the engine.
    static func from(_ error: Error) -> SyncError {
        switch error {
        case let sync as SyncError:
            return sync
        case let remote as RemoteError:
            return SyncError(remote)
        case let store as MetadataStoreError:
            switch store {
            case .noSuchRow, .notADirectory:
                return .noSuchItem
            case .anchorExpired:
                return .syncAnchorExpired
            case .invalidName(let name):
                return .unsupported("“\(name)” isn't a valid name on the server.")
            case .crossServerMove:
                return .unsupported("Items can't be moved between servers yet. Copy them instead.")
            case .invalidMove(let why):
                return .unsupported(why)
            case .corrupt(let why):
                return .other("Moor's local index is damaged: \(why)")
            case .unsupportedSchema(let version):
                return .other("Moor's local index has an unknown format (\(version)).")
            }
        case is CancellationError:
            return .cancelled
        default:
            return .other(String(describing: error))
        }
    }

    /// Whether the user should hear about this failure as a sync issue.
    /// Offline and sign-in problems show as server health instead, and the
    /// system retries them; the rest are internal or self-healing.
    var isUserVisibleIssue: Bool {
        switch self {
        case .filenameCollision, .permissionDenied, .noSpace, .unsupported, .other:
            return true
        case .noSuchItem, .directoryNotEmpty, .deletionRejected, .excludedFromSync,
             .serverUnreachable, .notAuthenticated, .syncAnchorExpired, .cancelled:
            return false
        }
    }

    public var description: String {
        switch self {
        case .noSuchItem: return "No such item"
        case .filenameCollision: return "An item with that name already exists"
        case .directoryNotEmpty: return "The folder isn't empty"
        case .deletionRejected(let reason): return reason ?? "Deletion was refused"
        case .excludedFromSync: return "Excluded from sync"
        case .serverUnreachable(let why): return "Server unreachable: \(why)"
        case .notAuthenticated(let why): return "Sign-in problem: \(why)"
        case .permissionDenied(let path): return "Permission denied: \(path)"
        case .noSpace(let path): return "Server is out of space: \(path)"
        case .syncAnchorExpired: return "Sync anchor expired"
        case .cancelled: return "Cancelled"
        case .unsupported(let why): return why
        case .other(let why): return why
        }
    }
}
