import Foundation
import os

/// Enforces a deadline on one remote operation, and turns Task
/// cancellation into the same abort path.
///
/// The watchdog fires when `limit` passes without a call to `progressed()`.
/// With no progress calls that is a plain deadline (metadata operations);
/// calling `progressed()` after every completed chunk makes it an idle
/// deadline (transfers). On firing, or on `cancel()`, it records why and
/// calls `onTrip` exactly once. `onTrip` must make every in-flight request
/// fail promptly; for SFTP that means closing the SSH connection.
///
/// Time is measured on `ContinuousClock`, which keeps running while the Mac
/// sleeps, so an operation stuck across a sleep trips on wake instead of
/// waiting out a fresh deadline on a connection that is certainly dead.
final class OperationWatchdog: Sendable {
    enum Trip: Sendable, Equatable {
        case none
        case timedOut
        case cancelled
    }

    private struct State {
        var trip: Trip = .none
        var lastProgress: ContinuousClock.Instant
        var limit: Duration
        var stopped = false
        var timer: Task<Void, Never>?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onTrip: @Sendable () -> Void

    init(limit: Duration, onTrip: @escaping @Sendable () -> Void) {
        self.state = OSAllocatedUnfairLock(initialState: State(lastProgress: .now, limit: limit))
        self.onTrip = onTrip
    }

    var trip: Trip { state.withLock { $0.trip } }

    func start() {
        let timer = Task { [weak self] in
            while true {
                guard let deadline = self?.currentDeadline() else { return }
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                } catch {
                    return // stopped
                }
                guard let self else { return }
                if self.fireIfExpired() { return }
            }
        }
        let stoppedAlready = state.withLock { s -> Bool in
            if s.stopped { return true }
            s.timer = timer
            return false
        }
        if stoppedAlready { timer.cancel() }
    }

    /// Restarts the idle clock.
    func progressed() {
        state.withLock { $0.lastProgress = .now }
    }

    /// Gives the operation a fresh deadline of `limit` from now, e.g. for a
    /// cleanup step after a failure.
    func reset(limit: Duration) {
        state.withLock {
            $0.limit = limit
            $0.lastProgress = .now
        }
    }

    /// The calling Task was cancelled.
    func cancel() {
        let fire = state.withLock { s -> Bool in
            guard s.trip == .none, !s.stopped else { return false }
            s.trip = .cancelled
            return true
        }
        if fire { onTrip() }
    }

    func stop() {
        let timer = state.withLock { s -> Task<Void, Never>? in
            s.stopped = true
            defer { s.timer = nil }
            return s.timer
        }
        timer?.cancel()
    }

    private func currentDeadline() -> ContinuousClock.Instant? {
        state.withLock { s in
            guard !s.stopped, s.trip == .none else { return nil }
            return s.lastProgress.advanced(by: s.limit)
        }
    }

    /// Returns true when the timer loop should end.
    private func fireIfExpired() -> Bool {
        enum Outcome { case fire, finished, keepWaiting }
        let outcome = state.withLock { s -> Outcome in
            guard !s.stopped, s.trip == .none else { return .finished }
            guard ContinuousClock.now >= s.lastProgress.advanced(by: s.limit) else { return .keepWaiting }
            s.trip = .timedOut
            return .fire
        }
        switch outcome {
        case .fire:
            onTrip()
            return true
        case .finished:
            return true
        case .keepWaiting:
            return false
        }
    }
}
