import Foundation
import FileProvider

/// Manages a single "Moor" umbrella NSFileProviderDomain under which every
/// saved connection appears as a virtual subfolder. Keeps the user's Finder
/// sidebar at one entry regardless of how many servers are saved.
public struct DomainManager: Sendable {
    public static let moorDomainIdentifier = NSFileProviderDomainIdentifier(rawValue: "moor-root")
    public static let moorDomainDisplayName = "Moor"

    public init() {}

    /// Registers the umbrella domain if it isn't already. Safe to call on every
    /// launch and after any connection-list change.
    public func ensureMoorDomainRegistered() async throws {
        let existing = try await domains()
        if existing.contains(where: { $0.identifier == Self.moorDomainIdentifier }) { return }
        let domain = NSFileProviderDomain(
            identifier: Self.moorDomainIdentifier,
            displayName: Self.moorDomainDisplayName
        )
        try await addDomain(domain)
    }

    /// Tell Finder to re-enumerate the Moor root — used when the user adds /
    /// renames / removes a connection so the server list refreshes.
    public func signalMoorRootRefresh() async {
        guard let manager = await moorManager() else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.signalEnumerator(for: .rootContainer) { _ in cont.resume() }
        }
    }

    /// Signal re-enumeration of a specific server's subfolder.
    public func signalServerRefresh(for connectionID: UUID) async {
        guard let manager = await moorManager() else { return }
        let container = ItemLocation.serverRoot(serverID: connectionID).identifier
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.signalEnumerator(for: container) { _ in cont.resume() }
        }
    }

    /// Signal re-enumeration of a specific nested directory under a server.
    /// Needed when the app writes to the server directly (bypassing the File
    /// Provider extension) — `signalServerRefresh` only refreshes the server's
    /// root enumerator, so deeply-nested folders the user has open in Finder
    /// stay stale. Pass the absolute remote path of the changed directory.
    public func signalPathRefresh(connectionID: UUID, path: String) async {
        guard let manager = await moorManager() else { return }
        let container = ItemLocation.file(serverID: connectionID, path: path).identifier
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.signalEnumerator(for: container) { _ in cont.resume() }
        }
    }

    /// Batch version of `signalPathRefresh` — signals each directory plus the
    /// server root (so ancestor folders in Finder also pick up any newly
    /// created intermediate directories).
    public func signalPathsRefresh(connectionID: UUID, paths: Set<String>) async {
        guard let manager = await moorManager() else { return }
        for path in paths {
            let container = ItemLocation.file(serverID: connectionID, path: path).identifier
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                manager.signalEnumerator(for: container) { _ in cont.resume() }
            }
        }
        let serverRoot = ItemLocation.serverRoot(serverID: connectionID).identifier
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.signalEnumerator(for: serverRoot) { _ in cont.resume() }
        }
    }

    /// When a connection is deleted, we want its server folder to disappear
    /// from Finder. The root re-enumeration does most of the work (the deleted
    /// server isn't in the returned list), but macOS's diffing is sometimes
    /// lazy and the stale folder lingers. This belt-and-braces call asks the
    /// system to evict the cached item explicitly.
    public func evictRemovedServer(connectionID: UUID) async {
        guard let manager = await moorManager() else { return }
        let serverIdentifier = ItemLocation.serverRoot(serverID: connectionID).identifier
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            manager.evictItem(identifier: serverIdentifier) { error in
                if let error {
                    MoorLog.app.info("evictItem(\(serverIdentifier.rawValue, privacy: .public)) returned \(String(describing: error), privacy: .public) — usually harmless if the item was never materialized")
                }
                cont.resume()
            }
        }
    }

    /// User-visible URL of a specific server's subfolder (the path Reveal in
    /// Finder should jump to). Returns the Moor root URL if the server is
    /// unknown — a graceful fallback.
    public func userVisibleURL(for connectionID: UUID) async throws -> URL? {
        guard let manager = await moorManager() else { return nil }
        let container = ItemLocation.serverRoot(serverID: connectionID).identifier
        do {
            return try await manager.getUserVisibleURL(for: container)
        } catch {
            return try? await manager.getUserVisibleURL(for: .rootContainer)
        }
    }

    public func moorRootURL() async throws -> URL? {
        guard let manager = await moorManager() else { return nil }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    /// User-visible URL of an arbitrary path inside a server's subtree. Used
    /// for plugin-driven "Reveal in Finder" actions (Quick Access folders).
    /// Falls back to the server's root URL if the deep path can't be resolved.
    public func userVisibleURL(connectionID: UUID, path: String) async throws -> URL? {
        guard let manager = await moorManager() else { return nil }
        let identifier = ItemLocation.file(serverID: connectionID, path: path).identifier
        do {
            return try await manager.getUserVisibleURL(for: identifier)
        } catch {
            return try await userVisibleURL(for: connectionID)
        }
    }

    public func domains() async throws -> [NSFileProviderDomain] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[NSFileProviderDomain], Error>) in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: domains) }
            }
        }
    }

    /// Removes any domain registered by this app that isn't the Moor umbrella
    /// (historical per-connection domains, or the umbrella registered under a
    /// different identifier). Called at app launch.
    public func removeLegacyDomains() async {
        let existing = (try? await domains()) ?? []
        for domain in existing where domain.identifier != Self.moorDomainIdentifier {
            MoorLog.app.info("Removing legacy per-connection domain \(domain.identifier.rawValue, privacy: .public)")
            try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                NSFileProviderManager.remove(domain) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }

    /// Fully unregisters the Moor domain and registers it again. Used to wipe
    /// stale File Provider replication state when Finder is showing cached
    /// items that no longer correspond to saved connections, or when the app
    /// icon needs to be re-cached by LaunchServices.
    public func resetMoorRegistration() async throws {
        let existing = (try? await domains()) ?? []
        for domain in existing where domain.identifier == Self.moorDomainIdentifier {
            MoorLog.app.info("Reset: removing Moor domain to clear cached state")
            try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                NSFileProviderManager.remove(domain) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
        try await ensureMoorDomainRegistered()
        await signalMoorRootRefresh()
        MoorLog.app.info("Reset: Moor domain re-registered")
    }

    private func addDomain(_ domain: NSFileProviderDomain) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.add(domain) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    private func moorManager() async -> NSFileProviderManager? {
        let existing = (try? await domains()) ?? []
        guard let domain = existing.first(where: { $0.identifier == Self.moorDomainIdentifier }) else {
            return nil
        }
        return NSFileProviderManager(for: domain)
    }
}
