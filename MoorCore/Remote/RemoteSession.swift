import Foundation

/// One connection's worth of remote access, as managed by
/// `RemoteSessionPool`. A session never reconnects by itself: once it is
/// dead it stays dead and the pool replaces it.
public protocol RemoteSession: AnyObject, RemoteFileSystem {
    /// False once the session is known to be closed or broken, or should be
    /// retired. The pool replaces such sessions instead of handing them out.
    var isReusable: Bool { get }

    /// Like `list`, but symlinks are reported as `.symlink` and never
    /// followed. Used by recursive delete so it can't descend through a link.
    func listUnresolved(_ path: String) async throws -> [RemoteItem]

    /// `upload` with the temporary sibling's name chosen by the caller, so
    /// the caller can remove it if this session dies mid-upload (a dead
    /// session can't clean up after itself).
    @discardableResult
    func upload(from localURL: URL, to path: String, temporaryName: String, progress: TransferProgress?) async throws -> RemoteItem

    /// Closes the connection. With `immediately == false`, operations
    /// already queued on the session run first; otherwise they fail with
    /// `.connectionLost`.
    func close(immediately: Bool) async
}

/// Thrown by a session that was already closed when an operation reached
/// it, for example because a cancelled request ahead of it in the queue
/// had to close the connection. Nothing was sent, so the pool may retry any
/// operation on a fresh session, idempotent or not.
public struct RemoteSessionClosedBeforeSending: Error, Sendable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

/// Makes connected sessions. Injectable so pool behaviour can be tested
/// without a server.
public protocol RemoteSessionFactory: Sendable {
    /// Connects and returns a ready session, or throws a `RemoteError`
    /// (`.unreachable`, `.authenticationFailed`, `.hostKeyMismatch`,
    /// `.cancelled`, …). Must enforce its own connect deadline.
    func makeSession(credentials: ResolvedCredentials) async throws -> any RemoteSession
}
