import Foundation

/// The only error type `RemoteFileSystem` implementations may throw.
///
/// The sync engine maps these cases one-to-one onto the File Provider error
/// contract, so classification has to be precise:
/// - A missing file must be `.notFound`, never `.other`. The system deletes
///   the local copy on noSuchItem.
/// - A dropped or half-open session must be `.connectionLost` or
///   `.timedOut`. Those are transient: the engine reconnects and retries
///   idempotent work.
/// - A login rejection must be `.authenticationFailed`. That is permanent
///   until the user edits the connection, so never retry it in a loop:
///   servers ban clients that do.
public enum RemoteError: Error, Sendable, Equatable, CustomStringConvertible {
    case notFound(path: String)
    case alreadyExists(path: String)
    case notEmpty(path: String)
    /// Directory where a file was expected, or the other way round.
    case wrongKind(path: String)
    case permissionDenied(path: String)
    case noSpace(path: String)

    /// The session dropped, or the channel closed, mid-operation.
    case connectionLost(String)
    /// The server stopped responding within the deadline.
    case timedOut(operation: String)
    /// No session could be established: DNS, refused, no route, TLS/SSH
    /// handshake failure.
    case unreachable(String)
    case authenticationFailed(String)
    case hostKeyMismatch(expected: String, actual: String)

    case cancelled
    /// Anything that fits nowhere else. `message` is human readable.
    case other(String)

    /// True when retrying the same operation after a reconnect may succeed.
    public var isTransient: Bool {
        switch self {
        case .connectionLost, .timedOut, .unreachable: return true
        default: return false
        }
    }

    /// True when the failure is about the session, not the path. The
    /// session must be discarded and re-established before reuse.
    public var invalidatesSession: Bool {
        switch self {
        case .connectionLost, .timedOut: return true
        default: return false
        }
    }

    public var description: String {
        switch self {
        case .notFound(let p): return "No such file or folder: \(p)"
        case .alreadyExists(let p): return "Already exists: \(p)"
        case .notEmpty(let p): return "Folder is not empty: \(p)"
        case .wrongKind(let p): return "Wrong item type at \(p)"
        case .permissionDenied(let p): return "Permission denied: \(p)"
        case .noSpace(let p): return "Server is out of space writing \(p)"
        case .connectionLost(let m): return "Connection lost: \(m)"
        case .timedOut(let op): return "Server did not respond in time (\(op))"
        case .unreachable(let m): return "Server unreachable: \(m)"
        case .authenticationFailed(let m): return "Sign-in rejected: \(m)"
        case .hostKeyMismatch: return "The server's identity (host key) changed"
        case .cancelled: return "Cancelled"
        case .other(let m): return m
        }
    }
}

extension RemoteError: LocalizedError {
    /// Lets `localizedDescription` (CLI, alerts, sync issues) carry the
    /// plain message instead of "RemoteError error 9".
    public var errorDescription: String? { description }
}
