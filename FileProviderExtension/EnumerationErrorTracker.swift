import FileProvider
import os
import MoorCore

/// Remembers the last error reported via `finishEnumeratingWithError` per
/// container so a subsequent successful enumeration can call
/// `NSFileProviderManager.signalErrorResolved` to clear Finder's sticky
/// cloud-with-! badge. Without this, a single transient failure (connect
/// timeout, host-key prompt, network blip) leaves the badge on the server
/// folder until the extension is killed.
final class EnumerationErrorTracker: @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let storage = OSAllocatedUnfairLock<[NSFileProviderItemIdentifier: NSError]>(initialState: [:])

    init(domain: NSFileProviderDomain) {
        self.domain = domain
    }

    func record(_ error: NSError, for container: NSFileProviderItemIdentifier) {
        storage.withLock { $0[container] = error }
    }

    func clearIfNeeded(for container: NSFileProviderItemIdentifier) {
        let previous: NSError? = storage.withLock { state in
            let prev = state[container]
            state[container] = nil
            return prev
        }
        guard let previous else { return }
        guard let manager = NSFileProviderManager(for: domain) else { return }
        manager.signalErrorResolved(previous) { error in
            if let error {
                MoorLog.fileProvider.error("signalErrorResolved failed for \(container.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
            } else {
                MoorLog.fileProvider.info("signalErrorResolved OK for \(container.rawValue, privacy: .public)")
            }
        }
    }
}
