import FileProvider
import UniformTypeIdentifiers
import AppKit
import os
import MoorCore

/// The single Moor File Provider extension. Hosts all saved servers under one
/// domain: the domain root lists server subfolders (named with each
/// connection's nickname), and drilling into one routes SFTP ops to that
/// server's pooled client.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    let domain: NSFileProviderDomain
    private let vault = CredentialVault()
    private let cachedConnections = OSAllocatedUnfairLock<[ServerConnection]>(initialState: [])
    private let clientsByServer = OSAllocatedUnfairLock<[UUID: any RemoteFileClient]>(initialState: [:])
    private let childCountCache = FolderCountCache()
    private let errorTracker: EnumerationErrorTracker
    private let staleness: StalenessScheduler
    private let statusRefresher: ServerStatusRefresher

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.errorTracker = EnumerationErrorTracker(domain: domain)
        self.staleness = StalenessScheduler(domain: domain)
        self.statusRefresher = ServerStatusRefresher(domain: domain)
        super.init()
        MoorLog.fileProvider.info("init(domain: \(domain.identifier.rawValue, privacy: .public))")
        reloadConnections()
    }

    func invalidate() {
        MoorLog.fileProvider.info("invalidate()")
        staleness.cancelAll()
        let snapshot = clientsByServer.withLock { map in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        Task {
            for client in snapshot { await client.disconnect() }
        }
    }

    // MARK: - Connection bookkeeping

    /// Reloads the connection list from the shared Keychain store. Called at
    /// init and again before any op that depends on the current list (so
    /// additions/removals in the main app surface without a full extension
    /// respawn).
    private func reloadConnections() {
        do {
            let store = try ConnectionStore()
            let connections = try store.load()
            cachedConnections.withLock { $0 = connections }
            MoorLog.fileProvider.info("reloadConnections: \(connections.count, privacy: .public) saved")
        } catch {
            MoorLog.fileProvider.error("reloadConnections failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func connections() -> [ServerConnection] {
        cachedConnections.withLock { $0 }
    }

    private func connection(for serverID: UUID) -> ServerConnection? {
        connections().first(where: { $0.id == serverID })
    }

    private func client(for serverID: UUID) async throws -> (any RemoteFileClient, ServerConnection) {
        let existing = clientsByServer.withLock { $0[serverID] }

        reloadConnections()
        guard let connection = connection(for: serverID) else {
            MoorLog.fileProvider.error("client(for:): no connection with id=\(serverID.uuidString, privacy: .public); cached=\(self.connections().count, privacy: .public)")
            throw NSFileProviderError(.noSuchItem)
        }

        if let existing {
            do {
                try await existing.connect()
                return (existing, connection)
            } catch {
                // Pool entry is bad (stale socket, server restarted, etc). Drop
                // it and fall through to create a fresh client. Don't retry
                // auth failures or host-key mismatches though — those are
                // permanent and should bubble up.
                if Retry.isTransient(error) {
                    MoorLog.fileProvider.info("Evicting stale pooled client for \(serverID.uuidString, privacy: .public)")
                    await existing.disconnect()
                    clientsByServer.withLock { $0[serverID] = nil }
                } else {
                    throw error
                }
            }
        }
        let creds = try vault.resolve(for: connection)
        let client = try RemoteFileClientFactory.make(connection: connection, credentials: creds)
        try await client.connect()
        clientsByServer.withLock { $0[serverID] = client }
        return (client, connection)
    }

    private func rootPath(of connection: ServerConnection) -> String {
        connection.defaultRemotePath.map(RemotePath.normalize) ?? RemotePath.rootPath
    }

    // MARK: - Required protocol methods

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("item(for: \(identifier.rawValue, privacy: .public))")
        guard let location = ItemLocation.decode(identifier) else {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }

        switch location {
        case .moorRoot:
            completionHandler(MoorFileProviderItem.moorRoot(displayName: DomainManager.moorDomainDisplayName), nil)
            return Progress()

        case .serverRoot(let serverID):
            reloadConnections()
            if let connection = connection(for: serverID) {
                completionHandler(MoorFileProviderItem.serverFolder(for: connection), nil)
            } else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
            }
            return Progress()

        case .file(let serverID, let path):
            Task {
                do {
                    let (client, connection) = try await client(for: serverID)
                    let parentPath = RemotePath.parent(of: path)
                    let entries = try await client.listDirectory(at: parentPath)
                    guard let match = entries.first(where: { $0.name == RemotePath.filename(of: path) }) else {
                        completionHandler(nil, NSFileProviderError(.noSuchItem))
                        return
                    }
                    let parentIdentifier = Self.parentIdentifier(for: path, serverID: serverID, rootPath: rootPath(of: connection))
                    completionHandler(MoorFileProviderItem.forRemote(match, serverID: serverID, parent: parentIdentifier), nil)
                } catch {
                    completionHandler(nil, FileProviderErrorMapper.map(error))
                }
            }
            return Progress()
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("fetchContents(for: \(itemIdentifier.rawValue, privacy: .public))")
        guard case .file(let serverID, let path) = ItemLocation.decode(itemIdentifier) else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        Task {
            do {
                let (client, connection) = try await client(for: serverID)
                let parentPath = RemotePath.parent(of: path)
                let entries = try await client.listDirectory(at: parentPath)
                guard let match = entries.first(where: { $0.name == RemotePath.filename(of: path) }) else {
                    completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                    return
                }
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension((path as NSString).pathExtension)
                try await client.downloadFile(at: path, to: tempURL)
                let parentIdentifier = Self.parentIdentifier(for: path, serverID: serverID, rootPath: rootPath(of: connection))
                completionHandler(tempURL,
                                  MoorFileProviderItem.forRemote(match, serverID: serverID, parent: parentIdentifier),
                                  nil)
            } catch {
                completionHandler(nil, nil, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    // MARK: - Create / modify / delete

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("createItem parent=\(itemTemplate.parentItemIdentifier.rawValue, privacy: .public) filename=\(itemTemplate.filename, privacy: .public)")
        guard let parentLocation = ItemLocation.decode(itemTemplate.parentItemIdentifier) else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return Progress()
        }

        // Can't create items directly in the Moor root — that's the server list.
        // Users must pick a server to drop into.
        guard let serverID = parentLocation.serverID else {
            completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
            return Progress()
        }

        let filename = itemTemplate.filename
        let isDirectory = itemTemplate.contentType == .folder
        let templateSize = (itemTemplate.documentSize ?? nil)?.int64Value
        Task {
            // Best-known target path for failure reporting. Starts as just the
            // filename in case `client(for:)` throws before we resolve the
            // server-rooted parent; upgraded to the full remote path as soon
            // as we have enough state to compute it.
            var recordedPath = filename
            do {
                let (client, connection) = try await client(for: serverID)
                let parentPath = Self.parentPath(for: parentLocation, rootOf: connection)
                let newPath = RemotePath.appending(filename, to: parentPath)
                recordedPath = newPath
                if isDirectory {
                    try await client.createDirectory(at: newPath)
                } else {
                    guard let url else {
                        completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                        return
                    }
                    try await client.uploadFile(at: url, to: newPath)
                }
                childCountCache.invalidate(serverID: serverID, path: parentPath)
                let created = MoorFileProviderItem(
                    itemIdentifier: ItemLocation.file(serverID: serverID, path: newPath).identifier,
                    parentItemIdentifier: itemTemplate.parentItemIdentifier,
                    filename: filename,
                    isDirectory: isDirectory,
                    size: templateSize,
                    modificationDate: Date()
                )
                completionHandler(created, [], false, nil)
            } catch {
                Self.recordSyncFailure(
                    kind: .create,
                    serverID: serverID,
                    path: recordedPath,
                    filename: filename,
                    error: error
                )
                completionHandler(nil, [], false, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("modifyItem id=\(item.itemIdentifier.rawValue, privacy: .public)")
        guard case .file(let serverID, let oldPath) = ItemLocation.decode(item.itemIdentifier),
              let parentLocation = ItemLocation.decode(item.parentItemIdentifier),
              parentLocation.serverID == serverID else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return Progress()
        }

        let newName = item.filename
        let isDirectory = item.contentType == .folder
        let sizeHint = (item.documentSize ?? nil)?.int64Value
        Task {
            // Track the most-specific path we know for failure reporting,
            // and which kind of operation is in flight (rename vs upload).
            var recordedPath = oldPath
            var failureKind: SyncFailure.Kind = .modify
            do {
                let (client, connection) = try await client(for: serverID)
                let newParentPath = Self.parentPath(for: parentLocation, rootOf: connection)
                let newPath = RemotePath.appending(newName, to: newParentPath)

                let pathChanged = changedFields.contains(.parentItemIdentifier) || changedFields.contains(.filename)
                if pathChanged && oldPath != newPath {
                    failureKind = .rename
                    try await client.rename(from: oldPath, to: newPath)
                    let oldParentPath = RemotePath.parent(of: oldPath)
                    childCountCache.invalidate(serverID: serverID, path: oldParentPath)
                    childCountCache.invalidate(serverID: serverID, path: newParentPath)
                    recordedPath = newPath
                    failureKind = .modify
                }
                if changedFields.contains(.contents), let newContents {
                    try await client.uploadFile(at: newContents, to: newPath)
                }

                let modified = MoorFileProviderItem(
                    itemIdentifier: ItemLocation.file(serverID: serverID, path: newPath).identifier,
                    parentItemIdentifier: item.parentItemIdentifier,
                    filename: newName,
                    isDirectory: isDirectory,
                    size: sizeHint,
                    modificationDate: Date()
                )
                completionHandler(modified, [], false, nil)
            } catch {
                Self.recordSyncFailure(
                    kind: failureKind,
                    serverID: serverID,
                    path: recordedPath,
                    filename: newName,
                    error: error
                )
                completionHandler(nil, [], false, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("deleteItem id=\(identifier.rawValue, privacy: .public)")
        guard case .file(let serverID, let path) = ItemLocation.decode(identifier) else {
            completionHandler(NSFileProviderError(.noSuchItem))
            return Progress()
        }

        // Protected-path guard: if any enabled plugin has claimed this path
        // for confirmation, bounce the delete back to the main app and
        // refuse the File Provider delete. The rejection error's
        // localizedDescription is what Finder shows in its error sheet.
        if let match = Self.protectedPath(for: serverID, path: path) {
            MoorLog.fileProvider.info(
                "deleteItem refused — protected by plugin \(match.pluginID, privacy: .public) (\(match.humanName, privacy: .public))"
            )
            Self.openDeleteRequest(connectionID: serverID, path: path, reason: match.reason)
            let message = "Moor is protecting \"\(match.humanName)\". Check Moor for a confirmation dialog."
            let error = NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
            completionHandler(error)
            return Progress()
        }

        Task {
            do {
                let (client, _) = try await client(for: serverID)
                try await client.remove(at: path)
                childCountCache.invalidate(serverID: serverID, path: RemotePath.parent(of: path))
                completionHandler(nil)
            } catch {
                Self.recordSyncFailure(
                    kind: .delete,
                    serverID: serverID,
                    path: path,
                    filename: RemotePath.filename(of: path),
                    error: error
                )
                completionHandler(FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    /// Looks up the protected path (if any) that matches a delete against the
    /// given server. Filters disabled plugins so turning a plugin off lifts
    /// its protection immediately.
    private static func protectedPath(for serverID: UUID, path: String) -> ProtectedPath? {
        let registry = ProtectedPathRegistry()
        let enabled = PluginEnabledStore()
        let all = registry.protectedPaths(connectionID: serverID)
        let active = all.filter { enabled.isEnabled(pluginID: $0.pluginID, default: true) }
        guard !active.isEmpty else { return nil }
        return ProtectedPathMatcher.match(deletePath: path, against: active)
    }

    /// Persists a failed File Provider operation to `SyncFailureStore`,
    /// flips the connection's shared status to `.failed`, and — only if the
    /// main app is already running — deep-links it via `moor://sync-failed`
    /// so the user gets an immediate "Sync Issues" surface in the app and a
    /// Notification Center alert. We deliberately don't re-launch a closed
    /// app on every error: the failure is persisted in App Group
    /// UserDefaults so it surfaces the next time the user opens Moor.
    private static func recordSyncFailure(
        kind: SyncFailure.Kind,
        serverID: UUID,
        path: String,
        filename: String,
        error: Error
    ) {
        let reason = HumanErrorFormatter.describe(error)
        let failure = SyncFailure(
            kind: kind,
            path: path,
            filename: filename,
            reason: reason
        )
        SyncFailureStore().record(failure, connectionID: serverID)
        ConnectionStatusStore().write(.failed, connectionID: serverID)
        MoorLog.fileProvider.error(
            "sync failure recorded: kind=\(kind.rawValue, privacy: .public) server=\(serverID, privacy: .public) path=\(path, privacy: .public) reason=\(reason, privacy: .public)"
        )

        let isMainAppRunning = NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier == "io.moor.Moor"
        }
        guard isMainAppRunning else { return }

        var components = URLComponents()
        components.scheme = "moor"
        components.host = "sync-failed"
        components.queryItems = [
            URLQueryItem(name: "server", value: serverID.uuidString),
            URLQueryItem(name: "failure", value: failure.id.uuidString)
        ]
        if let url = components.url {
            NSWorkspace.shared.open(url)
        }
    }

    /// Deep-links the main app to show the delete-confirmation sheet. Uses
    /// `NSWorkspace.shared.open` with a `moor://delete-request` URL — the
    /// same scheme handler in `MoorApp` resolves it to the sheet.
    private static func openDeleteRequest(connectionID: UUID, path: String, reason: String) {
        var components = URLComponents()
        components.scheme = "moor"
        components.host = "delete-request"
        components.queryItems = [
            URLQueryItem(name: "server", value: connectionID.uuidString),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "reason", value: reason)
        ]
        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Custom actions (Finder right-click menu)

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        MoorLog.fileProvider.info("performAction \(actionIdentifier.rawValue, privacy: .public) on \(itemIdentifiers.count, privacy: .public) items")

        switch actionIdentifier.rawValue {
        case "io.moor.Moor.showInApp":
            let serverID = itemIdentifiers.lazy.compactMap { ItemLocation.decode($0)?.serverID }.first
            var components = URLComponents()
            components.scheme = "moor"
            components.host = "connection"
            if let serverID {
                components.queryItems = [URLQueryItem(name: "id", value: serverID.uuidString)]
            }
            if let url = components.url {
                NSWorkspace.shared.open(url)
            }
            completionHandler(nil)
            return Progress()

        case "io.moor.Moor.refresh":
            // Signal re-enumeration of every container the right-click hit.
            // For a file/folder item we signal its parent; for server roots
            // and the Moor root itself we signal that container.
            let domain = self.domain
            Task {
                guard let manager = NSFileProviderManager(for: domain) else {
                    completionHandler(NSFileProviderError(.noSuchItem))
                    return
                }
                var containersToSignal: Set<NSFileProviderItemIdentifier> = []
                for identifier in itemIdentifiers {
                    containersToSignal.insert(Self.containerToRefresh(for: identifier))
                }
                for container in containersToSignal {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        manager.signalEnumerator(for: container) { _ in cont.resume() }
                    }
                }
                completionHandler(nil)
            }
            return Progress()

        default:
            completionHandler(NSFileProviderError(.cannotSynchronize))
            return Progress()
        }
    }

    /// Maps an arbitrary item identifier to the enumerator container whose
    /// re-enumeration would make that item "fresh". Folder-like items re-
    /// enumerate themselves; leaf file items re-enumerate their parent.
    private static func containerToRefresh(for identifier: NSFileProviderItemIdentifier) -> NSFileProviderItemIdentifier {
        guard let location = ItemLocation.decode(identifier) else { return .rootContainer }
        switch location {
        case .moorRoot, .serverRoot:
            return identifier
        case .file(let serverID, let path):
            // Heuristic: if the path looks like a directory (no extension),
            // re-enumerate it directly; otherwise refresh its parent.
            let looksLikeFile = !(path as NSString).pathExtension.isEmpty
            if looksLikeFile {
                let parent = RemotePath.parent(of: path)
                return parent == RemotePath.rootPath
                    ? ItemLocation.serverRoot(serverID: serverID).identifier
                    : ItemLocation.file(serverID: serverID, path: parent).identifier
            }
            return identifier
        }
    }

    // MARK: - Enumerator

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        reloadConnections()
        let location = ItemLocation.decode(containerItemIdentifier) ?? .moorRoot
        MoorLog.fileProvider.info("enumerator(\(containerItemIdentifier.rawValue, privacy: .public)) -> \(String(describing: location), privacy: .public)")

        let connectFn: ClientFactory = { [weak self] serverID in
            guard let self else { throw NSFileProviderError(.noSuchItem) }
            return try await self.client(for: serverID)
        }
        let lookupFn: ConnectionsLookup = { [weak self] in self?.connections() ?? [] }
        return MoorEnumerator(
            containerItemIdentifier: containerItemIdentifier,
            container: location,
            connect: connectFn,
            connections: lookupFn,
            childCountCache: childCountCache,
            errorTracker: errorTracker,
            staleness: staleness,
            statusRefresher: statusRefresher
        )
    }

    // MARK: - Helpers

    /// Identifier of the parent of a given remote path. If the parent is the
    /// server's configured root, returns the server-root identifier; otherwise
    /// a nested file identifier.
    private static func parentIdentifier(
        for path: String,
        serverID: UUID,
        rootPath: String
    ) -> NSFileProviderItemIdentifier {
        let parent = RemotePath.parent(of: path)
        if parent == rootPath {
            return ItemLocation.serverRoot(serverID: serverID).identifier
        }
        return ItemLocation.file(serverID: serverID, path: parent).identifier
    }

    /// Maps an ItemLocation to the remote POSIX path that should be used when
    /// creating/listing items *inside* that location.
    private static func parentPath(for location: ItemLocation, rootOf connection: ServerConnection) -> String {
        switch location {
        case .moorRoot:
            return connection.defaultRemotePath.map(RemotePath.normalize) ?? RemotePath.rootPath
        case .serverRoot:
            return connection.defaultRemotePath.map(RemotePath.normalize) ?? RemotePath.rootPath
        case .file(_, let path):
            return path
        }
    }
}
