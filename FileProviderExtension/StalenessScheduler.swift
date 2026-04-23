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
/// TTL is intentionally short so external edits (files added or changed on
/// the server outside Moor) surface on the next folder-open in Finder. The
/// cost is one SFTP `listDirectory` per folder view after any idle window —
/// cheap on a pooled connection, and the debounce above prevents loops while
/// the user is actively navigating.
final class StalenessScheduler: @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let ttl: Duration
    private let pending = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: Task<Void, Never>]>(initialState: [:])

    init(domain: NSFileProviderDomain, ttl: Duration = .seconds(2)) {
        self.domain = domain
        self.ttl = ttl
    }

    func scheduleRefresh(for identifier: NSFileProviderItemIdentifier) {
        let ttl = self.ttl
        let domain = self.domain
        let newTask = Task {
            do {
                try await Task.sleep(for: ttl)
            } catch {
                return
            }
            guard let manager = NSFileProviderManager(for: domain) else { return }
            MoorLog.fileProvider.info("stale-signal: fire signalEnumerator(\(identifier.rawValue, privacy: .public))")
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                manager.signalEnumerator(for: identifier) { _ in cont.resume() }
            }
        }

        let previous = pending.withLock { map -> Task<Void, Never>? in
            let prev = map[identifier]
            map[identifier] = newTask
            return prev
        }
        previous?.cancel()
    }

    func cancelAll() {
        let tasks = pending.withLock { map -> [Task<Void, Never>] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for task in tasks { task.cancel() }
    }
}
