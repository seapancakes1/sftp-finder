import FileProvider
import Foundation
import MoorCore
import os

/// Background connection prober that runs inside the FPE process. Triggered
/// by `MoorEnumerator` whenever Finder enumerates the Moor root — which
/// naturally bounds activity to "there is at least one open Moor Finder
/// window" without any extra signaling. No timers, no long-running tasks.
///
/// For each saved connection whose last `ConnectionStatusStore` record is
/// older than `staleness` (or missing), runs `RemoteFileClientFactory
/// .testConnection`, writes the new snapshot, and signals the moor-root
/// enumerator so Finder pulls a fresh item with an updated decoration.
///
/// Implemented as a `@unchecked Sendable` class (not an actor) so the probe
/// tasks truly parallelize — an actor would serialize every `await` point
/// and collapse `parallelism` to 1. All mutable state is `inFlight`,
/// protected by an `OSAllocatedUnfairLock`.
final class ServerStatusRefresher: @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private let store: ConnectionStatusStore
    private let staleness: TimeInterval
    private let parallelism: Int

    private let inFlight = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    init(
        domain: NSFileProviderDomain,
        vault: CredentialVault = CredentialVault(),
        knownHosts: KnownHostStore = KnownHostStore(),
        store: ConnectionStatusStore = ConnectionStatusStore(),
        staleness: TimeInterval = 120,
        parallelism: Int = 3
    ) {
        self.domain = domain
        self.vault = vault
        self.knownHosts = knownHosts
        self.store = store
        self.staleness = staleness
        self.parallelism = parallelism
    }

    /// Kicks off checks for every stale, non-in-flight connection. Returns
    /// immediately. Caller should not await; the work is fire-and-forget
    /// and results land asynchronously via `signalEnumerator`.
    func refresh(connections: [ServerConnection]) {
        let now = Date()
        let targets: [ServerConnection] = inFlight.withLock { set in
            let picked = connections.filter { connection in
                if set.contains(connection.id) { return false }
                guard let last = self.store.lastCheckedAt(connectionID: connection.id) else {
                    return true
                }
                return now.timeIntervalSince(last) >= self.staleness
            }
            for connection in picked { set.insert(connection.id) }
            return picked
        }
        guard !targets.isEmpty else { return }
        MoorLog.fileProvider.info("ServerStatusRefresher: probing \(targets.count, privacy: .public) stale connection(s)")

        Task.detached { [self] in
            await self.drain(targets: targets)
        }
    }

    private func drain(targets: [ServerConnection]) async {
        await withTaskGroup(of: Void.self) { group in
            var cursor = 0
            let initial = min(parallelism, targets.count)
            for _ in 0..<initial {
                let connection = targets[cursor]; cursor += 1
                group.addTask { await self.performCheck(for: connection) }
            }
            for await _ in group {
                guard cursor < targets.count else { continue }
                let connection = targets[cursor]; cursor += 1
                group.addTask { await self.performCheck(for: connection) }
            }
        }
    }

    private func performCheck(for connection: ServerConnection) async {
        defer { inFlight.withLock { $0.remove(connection.id) } }

        let snapshot: ConnectionStatusStore.Snapshot
        do {
            let credentials = try vault.resolve(for: connection)
            _ = try await RemoteFileClientFactory.testConnection(
                connection: connection,
                credentials: credentials,
                knownHosts: knownHosts
            )
            snapshot = .connected
            MoorLog.fileProvider.info("ServerStatusRefresher: \(connection.nickname, privacy: .public) connected")
        } catch {
            MoorLog.fileProvider.info("ServerStatusRefresher: \(connection.nickname, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            snapshot = .failed
        }

        store.write(snapshot, connectionID: connection.id)
        // Tell Finder the server item's metadata has changed so it re-reads
        // and pulls the new badge. Scoped to the root container — a single
        // signal refreshes every server folder's entry in the root listing.
        if let manager = NSFileProviderManager(for: domain) {
            manager.signalEnumerator(for: .rootContainer) { error in
                if let error {
                    MoorLog.fileProvider.error("signalEnumerator rootContainer failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }
}
