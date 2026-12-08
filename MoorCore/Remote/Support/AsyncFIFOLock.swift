import Foundation
import os

/// An async mutual-exclusion lock that grants ownership strictly in arrival
/// order. Unlike an actor, holding it across `await`s is the point: one
/// owner runs a whole multi-request operation before the next starts.
///
/// Waiting is cancellable: a waiter whose Task is cancelled leaves the queue
/// and `acquire()` throws `CancellationError`. Ownership itself is not tied
/// to a Task; whoever acquired must call `release()` exactly once.
final class AsyncFIFOLock: Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var isLocked = false
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func acquire() async throws {
        let id = state.withLock { s -> UInt64 in
            s.nextID &+= 1
            return s.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Action { case proceed, cancel, wait }
                let action: Action = state.withLock { s in
                    // Checked under the lock: if cancellation already fired,
                    // onCancel ran before we were queued and found nothing.
                    if Task.isCancelled { return .cancel }
                    if !s.isLocked {
                        s.isLocked = true
                        return .proceed
                    }
                    s.waiters.append(Waiter(id: id, continuation: continuation))
                    return .wait
                }
                switch action {
                case .proceed: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .wait: break
                }
            }
        } onCancel: {
            let removed = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let index = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return s.waiters.remove(at: index).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
    }

    /// Hands ownership to the longest waiter, or unlocks.
    func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Error>? in
            guard s.isLocked else {
                assertionFailure("AsyncFIFOLock released while unlocked")
                return nil
            }
            if s.waiters.isEmpty {
                s.isLocked = false
                return nil
            }
            return s.waiters.removeFirst().continuation
        }
        next?.resume()
    }

    /// Number of tasks waiting (for tests and diagnostics).
    var waiterCount: Int { state.withLock { $0.waiters.count } }
}
