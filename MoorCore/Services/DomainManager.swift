import Foundation
import FileProvider

/// The app's side of the File Provider domains.
///
/// Domains:
/// - "moor-root": the umbrella "Moor" location, always registered. Servers
///   whose `finderPresentation` is `.umbrella` appear as subfolders.
/// - "server-<UUID>": one per server whose `finderPresentation` is
///   `.ownLocation`.
///
/// Refreshing: File Provider never re-enumerates a materialized folder, and
/// signalling anything but the working set does nothing in a replicated
/// extension (NSFileProviderManager.h). So every "refresh" here records a
/// rescan request in the App Group and signals the domain's working set.
/// That wakes the extension, which runs the scans and publishes what
/// changed.
///
/// Removals always use `.preserveDirtyUserData`, so edits that never reached
/// the server are kept on disk instead of being destroyed.
public struct DomainManager: Sendable {
    public static let moorDomainIdentifier = NSFileProviderDomainIdentifier(rawValue: SyncDomainKind.umbrellaDomainIdentifier)
    public static let moorDomainDisplayName = "Moor"

    public init() {}

    // MARK: - Registration

    /// Registers the umbrella domain, plus a domain for every server that
    /// asks for its own Finder location, and removes own-location domains
    /// that are no longer wanted.
    public func ensureMoorDomainRegistered() async throws {
        let connections = (try? ConnectionStore().load()) ?? []
        try await syncDomains(connections: connections)
    }

    public func syncDomains(connections: [ServerConnection]) async throws {
        let existing = try await domains()
        var wanted: [NSFileProviderDomainIdentifier: String] = [Self.moorDomainIdentifier: Self.moorDomainDisplayName]
        for connection in connections where connection.finderPresentation == .ownLocation {
            let id = NSFileProviderDomainIdentifier(rawValue: SyncDomainKind.single(serverID: connection.id).domainIdentifier)
            wanted[id] = connection.nickname
        }

        for domain in existing where wanted[domain.identifier] == nil {
            await remove(domain, reason: "no longer configured")
        }
        for (identifier, displayName) in wanted {
            let current = existing.first { $0.identifier == identifier }
            if let current, current.displayName == displayName { continue }
            // Adding a domain whose identifier already exists updates its
            // display name (not trash syncing; see currentSchemaVersion).
            try await NSFileProviderManager.add(Self.makeDomain(identifier: identifier, displayName: displayName))
            MoorLog.app.info("Registered domain \(identifier.rawValue, privacy: .public) (\(displayName, privacy: .public))")
        }
    }

    /// Moor's servers have no trash, so Finder must not offer one: with
    /// trash syncing on (the default), the system moves trashed items into
    /// a trash container the extension doesn't have, and asks to list it.
    /// Off, Finder deletes on the server after asking, as on a network share.
    static func makeDomain(identifier: NSFileProviderDomainIdentifier, displayName: String) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(identifier: identifier, displayName: displayName)
        domain.supportsSyncingTrash = false
        return domain
    }

    /// Kept for call-site compatibility; `syncDomains` does this now.
    public func removeLegacyDomains() async {
        do {
            try await ensureMoorDomainRegistered()
        } catch {
            MoorLog.app.error("removeLegacyDomains: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Migration

    private static let bundleIDKey = "moor.domain.lastBundleID"
    private static let schemaVersionKey = "moor.domain.schemaVersion"
    private static let preservedDataKey = "moor.domain.preservedDataURLs"
    /// 3 = the current sync engine: new identifiers, new metadata store,
    /// new decorations. Domains registered by the first release (v1) must
    /// be replaced.
    /// 4 = trash syncing off (`makeDomain`). Re-adding a domain doesn't
    /// change that setting, so domains from 1.0 and 1.0.1 are replaced.
    private static let currentSchemaVersion = 4

    /// Replaces domains registered under an older contract. Safe to call on
    /// every launch.
    ///
    /// v1 domains hold items under v1's path-based identifiers, which the
    /// current extension doesn't understand. The only clean way forward is to remove
    /// them and register again. `.preserveDirtyUserData` keeps any local
    /// edits that never reached the server; their location is logged and
    /// recorded under `preservedDataURLs`.
    public func migrateIfNeeded() async {
        let defaults = AppGroup.defaults
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let storedSchema = defaults.object(forKey: Self.schemaVersionKey) as? Int ?? 0
        let storedBundle = defaults.string(forKey: Self.bundleIDKey)
        guard storedSchema < Self.currentSchemaVersion || storedBundle != bundleID else { return }

        MoorLog.app.info("Domain migration: schema v\(storedSchema, privacy: .public) → v\(Self.currentSchemaVersion, privacy: .public)")
        do {
            for domain in try await domains() {
                await remove(domain, reason: "migration")
            }
            try await ensureMoorDomainRegistered()
            defaults.set(Self.currentSchemaVersion, forKey: Self.schemaVersionKey)
            defaults.set(bundleID, forKey: Self.bundleIDKey)
        } catch {
            MoorLog.app.error("Domain migration failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Where removed domains' unsynced local edits were preserved.
    public static var preservedDataURLs: [URL] {
        (AppGroup.defaults.stringArray(forKey: preservedDataKey) ?? []).compactMap(URL.init(string:))
    }

    /// Removes and re-registers every domain. A last resort for a wedged
    /// Finder state; unsynced edits are preserved.
    public func resetMoorRegistration() async throws {
        for domain in try await domains() {
            await remove(domain, reason: "reset")
        }
        try await ensureMoorDomainRegistered()
    }

    private func remove(_ domain: NSFileProviderDomain, reason: String) async {
        do {
            let preserved = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
            MoorLog.app.info("Removed domain \(domain.identifier.rawValue, privacy: .public) (\(reason, privacy: .public)); preserved: \(preserved?.path ?? "nothing", privacy: .public)")
            if let preserved {
                let defaults = AppGroup.defaults
                var urls = defaults.stringArray(forKey: Self.preservedDataKey) ?? []
                urls.append(preserved.absoluteString)
                defaults.set(Array(urls.suffix(20)), forKey: Self.preservedDataKey)
            }
        } catch {
            MoorLog.app.error("Removing domain \(domain.identifier.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Refresh

    /// Asks every domain's extension to reload settings and publish changes.
    /// Call after the connection list changes.
    public func signalMoorRootRefresh() async {
        for domain in (try? await domains()) ?? [] {
            await signalWorkingSet(domain)
        }
    }

    /// Rescans every watched folder of a server.
    public func signalServerRefresh(for connectionID: UUID) async {
        SyncSharedState.requestRescan(serverID: connectionID, path: nil)
        await signalDomains(of: connectionID)
    }

    /// Rescans one remote folder (e.g. after the app changed files in it).
    public func signalPathRefresh(connectionID: UUID, path: String) async {
        SyncSharedState.requestRescan(serverID: connectionID, path: RemotePath.normalize(path))
        await signalDomains(of: connectionID)
    }

    public func signalPathsRefresh(connectionID: UUID, paths: Set<String>) async {
        for path in paths {
            SyncSharedState.requestRescan(serverID: connectionID, path: RemotePath.normalize(path))
        }
        await signalDomains(of: connectionID)
    }

    /// Wakes one domain's extension (the system calls its working-set
    /// enumerator, launching it if needed).
    public func signalWorkingSet(domainIdentifier: String) async {
        guard let domain = ((try? await domains()) ?? []).first(where: { $0.identifier.rawValue == domainIdentifier }) else { return }
        await signalWorkingSet(domain)
    }

    /// A server was removed. Its extension drops the server's items when it
    /// next reloads settings.
    public func evictRemovedServer(connectionID: UUID) async {
        SyncSharedState.clear(serverID: connectionID)
        await signalMoorRootRefresh()
    }

    private func signalDomains(of connectionID: UUID) async {
        let all = (try? await domains()) ?? []
        let own = SyncDomainKind.single(serverID: connectionID).domainIdentifier
        let targets = all.filter { $0.identifier.rawValue == own || $0.identifier == Self.moorDomainIdentifier }
        for domain in targets {
            await signalWorkingSet(domain)
        }
    }

    private func signalWorkingSet(_ domain: NSFileProviderDomain) async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        do {
            try await manager.signalEnumerator(for: .workingSet)
        } catch {
            MoorLog.app.error("signal(\(domain.identifier.rawValue, privacy: .public)) failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Locations

    /// The server's folder in Finder: its subfolder of "Moor", or the root
    /// of its own location.
    public func userVisibleURL(for connectionID: UUID) async throws -> URL? {
        let all = try await domains()
        let own = SyncDomainKind.single(serverID: connectionID).domainIdentifier
        if let domain = all.first(where: { $0.identifier.rawValue == own }), let manager = NSFileProviderManager(for: domain) {
            return try await manager.getUserVisibleURL(for: .rootContainer)
        }
        guard let manager = await moorManager() else { return nil }
        let serverFolder = NSFileProviderItemIdentifier(SyncItemID.server(connectionID).rawValue)
        // nil until Finder has created the server's folder. Never answer
        // with the Moor root instead: callers write into the URL.
        return try? await manager.getUserVisibleURL(for: serverFolder)
    }

    public func moorRootURL() async throws -> URL? {
        guard let manager = await moorManager() else { return nil }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    /// Local URL for a remote path. Path-based identifiers no longer exist,
    /// so this joins the path, relative to the server's root folder, onto
    /// the server folder's URL. Opening it makes Finder materialize any
    /// folders on the way.
    public func userVisibleURL(connectionID: UUID, path: String) async throws -> URL? {
        guard let base = try await userVisibleURL(for: connectionID) else { return nil }
        let connection = (try? ConnectionStore().load())?.first { $0.id == connectionID }
        let root = RemotePath.normalizeUserInput(connection?.defaultRemotePath ?? RemotePath.rootPath)
        let target = RemotePath.normalize(path)
        guard let relative = Self.relativePath(of: target, under: root) else { return base }
        return relative.isEmpty ? base : base.appendingPathComponent(relative)
    }

    static func relativePath(of path: String, under root: String) -> String? {
        if path == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    public func domains() async throws -> [NSFileProviderDomain] {
        try await NSFileProviderManager.domains()
    }

    private func moorManager() async -> NSFileProviderManager? {
        let all = (try? await domains()) ?? []
        guard let domain = all.first(where: { $0.identifier == Self.moorDomainIdentifier }) else { return nil }
        return NSFileProviderManager(for: domain)
    }
}
