import Foundation
import os

/// Resumes a continuation at most once; later attempts report `false`.
final class ResumeOnce<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var pending: Result<T, Error>?
        var done = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    /// Installs the continuation. If a result arrived first, resumes now.
    func install(_ continuation: CheckedContinuation<T, Error>) {
        let early = state.withLockUnchecked { s -> Result<T, Error>? in
            if let pending = s.pending {
                s.pending = nil
                return pending
            }
            s.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    /// Delivers `result` if nothing was delivered yet. Returns whether it won.
    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        let action = state.withLockUnchecked { s -> CheckedContinuation<T, Error>?? in
            guard !s.done else { return .none }
            s.done = true
            if let continuation = s.continuation {
                s.continuation = nil
                return .some(continuation)
            }
            s.pending = result
            return .some(nil)
        }
        switch action {
        case .none:
            return false
        case .some(let continuation):
            continuation?.resume(with: result)
            return true
        }
    }
}

enum DeadlineRace {
    /// Awaits `task` but gives up after `limit` (throwing `timeoutError`) or
    /// when the calling Task is cancelled (throwing `RemoteError.cancelled`).
    /// `task` itself keeps running in either case. With
    /// `cancelTaskOnGiveUp` it is cancelled cooperatively (leave it off when
    /// other callers share the task), and if it still produces a value after
    /// we gave up, `onAbandon` receives it so it can be released (e.g. a
    /// connection that finished handshaking after its deadline).
    static func value<T: Sendable>(
        of task: Task<T, Error>,
        limit: Duration?,
        timeoutError: RemoteError,
        cancelTaskOnGiveUp: Bool = true,
        onAbandon: @escaping @Sendable (T) async -> Void
    ) async throws -> T {
        let once = ResumeOnce<T>()
        let observer = Task {
            let result = await task.result
            if !once.resume(with: result), case .success(let value) = result {
                await onAbandon(value)
            }
        }
        let timer: Task<Void, Never>? = limit.map { limit in
            Task {
                do {
                    try await Task.sleep(for: limit, clock: .continuous)
                } catch {
                    return
                }
                if once.resume(with: .failure(timeoutError)), cancelTaskOnGiveUp { task.cancel() }
            }
        }
        defer { timer?.cancel() }
        _ = observer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
            }
        } onCancel: {
            if once.resume(with: .failure(RemoteError.cancelled)), cancelTaskOnGiveUp { task.cancel() }
        }
    }
}
