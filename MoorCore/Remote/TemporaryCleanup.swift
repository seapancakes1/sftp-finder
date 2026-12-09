import Foundation

/// A hidden upload temporary (`RemoteTempNaming`) left on the server when an
/// upload or a replace failed and it couldn't be removed then, usually
/// because the connection was gone. Kept until the server answers again,
/// across processes when the host persists it
/// (`TemporaryCleanupRetrying`).
public struct PendingTemporaryCleanup: Codable, Hashable, Sendable {
    public var path: String
    /// The file the temporary was for.
    public var target: String
    /// Size the temporary has once complete. If the target is missing and
    /// the temporary is at least this big, it's the only copy of that
    /// content and is kept. nil: it can never be the only copy.
    public var completeSize: Int64?
    public var since: Date

    public init(path: String, target: String, completeSize: Int64?, since: Date) {
        self.path = path
        self.target = target
        self.completeSize = completeSize
        self.since = since
    }
}

/// A remote file system that retries removing upload temporaries it
/// couldn't remove at the time, once the server answers again.
public protocol TemporaryCleanupRetrying: RemoteFileSystem {
    /// Adds cleanups saved by an earlier process and reports every change
    /// to the list, so the host can save it.
    func setPendingCleanups(
        _ pending: [PendingTemporaryCleanup],
        onChange: (@Sendable ([PendingTemporaryCleanup]) -> Void)?
    ) async
}

enum TemporaryCleanup {
    enum Outcome: Equatable {
        /// Removed, already gone, deliberately kept, or impossible (e.g.
        /// permission denied): stop tracking it.
        case done
        /// The server couldn't be asked; try again later.
        case retryLater
    }

    /// Cap on tracked cleanups per server; the oldest are dropped.
    static let maxPending = 200

    static func run(
        _ cleanup: PendingTemporaryCleanup,
        stat: (String) async throws -> RemoteItem,
        remove: (String) async throws -> Void
    ) async -> Outcome {
        do {
            var targetPresent = true
            do {
                _ = try await stat(cleanup.target)
            } catch RemoteError.notFound {
                targetPresent = false
            }
            if !targetPresent, let completeSize = cleanup.completeSize {
                do {
                    let temporary = try await stat(cleanup.path)
                    if temporary.size >= completeSize {
                        MoorLog.sftp.error("Kept \(cleanup.path, privacy: .public): it's complete but \(cleanup.target, privacy: .public) is missing")
                        return .done
                    }
                } catch RemoteError.notFound {
                    return .done
                }
            }
            do {
                try await remove(cleanup.path)
            } catch RemoteError.notFound {}
            return .done
        } catch let error as RemoteError {
            switch error {
            case .unreachable, .connectionLost, .timedOut, .authenticationFailed, .hostKeyMismatch, .cancelled:
                return .retryLater
            default:
                MoorLog.sftp.error("Couldn't remove \(cleanup.path, privacy: .public): \(error.description, privacy: .public)")
                return .done
            }
        } catch {
            return .done
        }
    }

    /// `list` with `added` merged in by path, capped to the newest.
    static func merged(_ list: [PendingTemporaryCleanup], _ added: [PendingTemporaryCleanup]) -> [PendingTemporaryCleanup] {
        var byPath: [String: PendingTemporaryCleanup] = [:]
        for cleanup in list + added { byPath[cleanup.path] = byPath[cleanup.path] ?? cleanup }
        let ordered = byPath.values.sorted { ($0.since, $0.path) < ($1.since, $1.path) }
        return Array(ordered.suffix(maxPending))
    }
}
