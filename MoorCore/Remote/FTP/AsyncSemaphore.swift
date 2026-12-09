import Foundation

/// A counting semaphore for async code. Waiters are served FIFO and a waiting
/// Task that is cancelled leaves the queue immediately with `CancellationError`.
actor AsyncSemaphore {
    private var available: Int
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var cancelledEarly: Set<UInt64> = []
    private var nextID: UInt64 = 0

    init(value: Int) {
        available = max(1, value)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
            return
        }
        nextID &+= 1
        let id = nextID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if cancelledEarly.remove(id) != nil {
                    cont.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, cont))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        } else {
            // The cancel handler ran before the continuation was queued (or
            // the waiter was already served; a stale id in the set is harmless
            // because ids are never reused).
            cancelledEarly.insert(id)
        }
    }
}
