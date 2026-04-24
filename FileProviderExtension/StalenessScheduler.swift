import FileProvider
import Foundation
import os
import MoorCore

/// After each successful remote enumeration, schedules a `signalEnumerator`
/// call for that container after a TTL. This makes `fileproviderd` treat the
/// cached listing as stale on the next Finder navigation, so that re-opening a
/// folder re-hits the server instead of serving stale items — even when the
/// main Moor app is closed. Per-identifier timers are debounced: a new
/// enumeration of the same container cancels any pending signal and schedules
/// a fresh one.
///
/// The TTL adapts per-container based on whether anything changed between
/// consecutive listings. Callers pass a `fingerprint` (a hash of the listing
/// contents). When the next listing's fingerprint matches the prior one, the
/// TTL doubles (up to `maxTTL`); when it differs, the TTL resets to `baseTTL`.
/// The effect: folders with churn re-check at ~2s; idle folders back off to
/// ~15s so an open-but-untouched window doesn't pound the server.
final class StalenessScheduler: @unchecked Sendable {
    private struct Entry {
        let task: Task<Void, Never>
        let fingerprint: Int?
        let ttl: Duration
    }

    private let domain: NSFileProviderDomain
    private let baseTTL: Duration
    private let maxTTL: Duration
    private let pending = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: Entry]>(initialState: [:])

    init(
        domain: NSFileProviderDomain,
        baseTTL: Duration = .seconds(2),
        maxTTL: Duration = .seconds(15)
    ) {
        self.domain = domain
        self.baseTTL = baseTTL
        self.maxTTL = maxTTL
    }

    func scheduleRefresh(for identifier: NSFileProviderItemIdentifier, fingerprint: Int? = nil) {
        let domain = self.domain
        let baseTTL = self.baseTTL
        let maxTTL = self.maxTTL

        let previousTask = pending.withLock { map -> Task<Void, Never>? in
            let prior = map[identifier]
            let nextTTL: Duration = {
                if let prior, let fp = fingerprint, prior.fingerprint == fp {
                    return Self.doubled(prior.ttl, cap: maxTTL)
                }
                return baseTTL
            }()

            let newTask = Task {
                do {
                    try await Task.sleep(for: nextTTL)
                } catch {
                    return
                }
                guard let manager = NSFileProviderManager(for: domain) else { return }
                MoorLog.fileProvider.info("stale-signal: fire signalEnumerator(\(identifier.rawValue, privacy: .public)) ttl=\(Self.describe(nextTTL), privacy: .public)")
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    manager.signalEnumerator(for: identifier) { _ in cont.resume() }
                }
            }

            map[identifier] = Entry(task: newTask, fingerprint: fingerprint, ttl: nextTTL)
            return prior?.task
        }
        previousTask?.cancel()
    }

    func cancelAll() {
        let tasks = pending.withLock { map -> [Task<Void, Never>] in
            let values = map.values.map(\.task)
            map.removeAll()
            return values
        }
        for task in tasks { task.cancel() }
    }

    private static func doubled(_ current: Duration, cap: Duration) -> Duration {
        let next = current * 2
        return next > cap ? cap : next
    }

    private static func describe(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.1fs", seconds)
    }
}
