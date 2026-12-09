import AppKit
import FileProvider
import UniformTypeIdentifiers
import os
import MoorCore

/// File Provider entry point. Every callback is a thin translation onto
/// `SyncEngine` (MoorCore/Sync/Engine), which holds all the sync behaviour
/// and is unit-tested without this framework.
///
/// One instance per domain: the umbrella "Moor" domain (servers as
/// subfolders) or a server that has its own Finder location.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    let domain: NSFileProviderDomain
    private let host: ExtensionHost
    private let materializedRefresh = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.host = ExtensionHost(domain: domain)
        super.init()
        MoorLog.fileProvider.info("init(domain: \(domain.identifier.rawValue, privacy: .public))")
        host.start()
    }

    func invalidate() {
        MoorLog.fileProvider.info("invalidate(\(self.domain.identifier.rawValue, privacy: .public))")
        materializedRefresh.withLock { $0?.cancel() }
        host.shutdown()
    }

    // MARK: - Plumbing

    private static var cancelledError: NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
    }

    /// Runs `body` in a Task tied to `progress`. Cancelling the progress
    /// cancels the Task and completes with NSUserCancelledError, as the
    /// header requires. `Once` guarantees exactly one completion.
    private func run<Handler>(
        _ progress: Progress,
        _ once: Once<Handler>,
        cancel: @escaping (Handler) -> Void,
        _ body: @escaping @Sendable (SyncEngine) async -> Void
    ) -> Progress {
        let host = self.host
        let task = Task {
            let engine = await host.ready()
            await body(engine)
        }
        progress.cancellationHandler = {
            task.cancel()
            once.call(cancel)
        }
        return progress
    }

    private func syncID(_ identifier: NSFileProviderItemIdentifier) -> SyncItemID? {
        FileProviderItem.syncID(for: identifier)
    }

    // MARK: - Items

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let id = syncID(identifier) else {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return progress
        }
        let once = Once(completionHandler)
        let host = self.host
        return run(progress, once, cancel: { $0(nil, Self.cancelledError) }) { engine in
            do {
                let item: SyncItem
                do {
                    item = try await engine.item(for: id)
                } catch SyncError.noSuchItem where id.isServer {
                    // A server added a moment ago (the app asks for its
                    // folder's URL right after saving it): read the saved
                    // settings, then look again.
                    await host.reloadConfiguration(force: false)
                    item = try await engine.item(for: id)
                }
                once.call { $0(FileProviderItem(item), nil) }
            } catch {
                once.call { $0(nil, ErrorMapping.nsError(error)) }
            }
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        guard let id = syncID(itemIdentifier) else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }
        let directory = temporaryDirectory()
        let once = Once(completionHandler)
        return run(progress, once, cancel: { $0(nil, nil, Self.cancelledError) }) { engine in
            do {
                if let size = try? await engine.item(for: id).size, size > 0 {
                    progress.totalUnitCount = size
                }
                MoorLog.sync.debug("fetch \(id.rawValue, privacy: .public)")
                let (url, item) = try await engine.fetchContents(id, into: directory) { bytes in
                    progress.completedUnitCount = min(bytes, progress.totalUnitCount)
                }
                MoorLog.sync.debug("fetched \(id.rawValue, privacy: .public): \(item.size ?? -1, privacy: .public) bytes")
                once.call { $0(url, FileProviderItem(item), nil) }
            } catch {
                MoorLog.fileProvider.error("fetchContents \(id.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                once.call { $0(nil, nil, ErrorMapping.nsError(error)) }
            }
        }
    }

    private func temporaryDirectory() -> URL {
        if let manager = NSFileProviderManager(for: domain), let url = try? manager.temporaryDirectoryURL() {
            return url
        }
        return FileManager.default.temporaryDirectory
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        guard let parentID = syncID(itemTemplate.parentItemIdentifier) else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return progress
        }
        let type = itemTemplate.contentType ?? .data
        let kind: SyncEngine.CreateRequest.Kind
        if type.conforms(to: .folder) || type.conforms(to: .directory) {
            kind = .directory
        } else if type.conforms(to: .symbolicLink) {
            kind = .symlink
        } else {
            kind = .file
        }
        let createRequest = SyncEngine.CreateRequest(
            parentID: parentID,
            filename: itemTemplate.filename,
            kind: kind,
            contents: fields.contains(.contents) ? url : nil,
            mayAlreadyExist: options.contains(.mayAlreadyExist),
            contentModificationDate: itemTemplate.contentModificationDate ?? nil
        )
        if let size = itemTemplate.documentSize??.int64Value, size > 0 { progress.totalUnitCount = size }
        let once = Once(completionHandler)
        return run(progress, once, cancel: { $0(nil, [], false, Self.cancelledError) }) { engine in
            do {
                let result = try await engine.createItem(createRequest) { bytes in
                    progress.completedUnitCount = min(bytes, progress.totalUnitCount)
                }
                once.call { $0(FileProviderItem(result.item), [], result.shouldFetchContent, nil) }
            } catch {
                if case SyncError.excludedFromSync = error {
                    MoorLog.fileProvider.debug("excluded from sync: \(createRequest.filename, privacy: .public)")
                } else {
                    MoorLog.fileProvider.error("createItem \(createRequest.filename, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
                once.call { $0(nil, [], false, ErrorMapping.nsError(error)) }
            }
        }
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
        let progress = Progress(totalUnitCount: 100)
        guard let id = syncID(item.itemIdentifier) else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return progress
        }
        var newParentID: SyncItemID?
        if changedFields.contains(.parentItemIdentifier) {
            guard let parent = syncID(item.parentItemIdentifier) else {
                completionHandler(nil, [], false, ErrorMapping.nsError(SyncError.unsupported("Moving items to the Trash isn't supported.")))
                return progress
            }
            newParentID = parent
        }
        let modifyRequest = SyncEngine.ModifyRequest(
            id: id,
            baseContentVersion: version.contentVersion,
            newParentID: newParentID,
            newFilename: changedFields.contains(.filename) ? item.filename : nil,
            contents: changedFields.contains(.contents) ? newContents : nil
        )
        if let size = item.documentSize??.int64Value, size > 0 { progress.totalUnitCount = size }
        let once = Once(completionHandler)
        return run(progress, once, cancel: { $0(nil, [], false, Self.cancelledError) }) { engine in
            do {
                let result = try await engine.modifyItem(modifyRequest) { bytes in
                    progress.completedUnitCount = min(bytes, progress.totalUnitCount)
                }
                MoorLog.sync.debug("modified \(id.rawValue, privacy: .public): fields \(changedFields.rawValue, privacy: .public), contents \(modifyRequest.contents != nil, privacy: .public), fetch after \(result.shouldFetchContent, privacy: .public)")
                // Fields Moor doesn't store (dates, tags, xattrs) are
                // accepted and dropped rather than left pending forever.
                once.call { $0(FileProviderItem(result.item), [], result.shouldFetchContent, nil) }
            } catch {
                MoorLog.fileProvider.error("modifyItem \(id.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                once.call { $0(nil, [], false, ErrorMapping.nsError(error)) }
            }
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let id = syncID(identifier) else {
            // Unknown to us: already gone, which is what was asked.
            completionHandler(nil)
            return progress
        }
        let recursive = options.contains(.recursive)
        let base = version.contentVersion
        let once = Once(completionHandler)
        return run(progress, once, cancel: { $0(Self.cancelledError) }) { engine in
            do {
                try await engine.deleteItem(id, baseContentVersion: base, recursive: recursive)
                once.call { $0(nil) }
            } catch {
                MoorLog.fileProvider.error("deleteItem \(id.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                once.call { $0(ErrorMapping.nsError(error)) }
            }
        }
    }

    // MARK: - Enumeration

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet {
            return WorkingSetEnumerator(host: host)
        }
        if containerItemIdentifier == .trashContainer {
            return EmptyTrashEnumerator()
        }
        guard let id = syncID(containerItemIdentifier) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return ContainerEnumerator(container: id, host: host)
    }

    /// The materialized set changed. Per the header, record the change and
    /// do the work later as a timed task.
    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        let host = self.host
        let domain = self.domain
        materializedRefresh.withLock { pending in
            pending?.cancel()
            pending = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let manager = NSFileProviderManager(for: domain) else { return }
                let engine = await host.ready()
                await MaterializedSetReader.refresh(manager: manager, engine: engine)
            }
        }
        completionHandler()
    }

    func importDidFinish(completionHandler: @escaping () -> Void) {
        MoorLog.fileProvider.info("importDidFinish(\(self.domain.identifier.rawValue, privacy: .public))")
        completionHandler()
    }

    // MARK: - Finder actions

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let ids = itemIdentifiers.compactMap(FileProviderItem.syncID(for:))
        let once = Once(completionHandler)
        switch actionIdentifier.rawValue {
        case "io.moor.Moor.refresh":
            return run(progress, once, cancel: { $0(Self.cancelledError) }) { engine in
                do {
                    try await engine.refresh(ids.isEmpty ? [.root] : ids)
                    once.call { $0(nil) }
                } catch {
                    once.call { $0(ErrorMapping.nsError(error)) }
                }
            }

        case "io.moor.Moor.reconnect":
            let host = self.host
            return run(progress, once, cancel: { $0(Self.cancelledError) }) { engine in
                var serverIDs: [UUID] = []
                for id in ids {
                    if let found = await engine.serverID(for: id), !serverIDs.contains(found) { serverIDs.append(found) }
                }
                await host.resetConnectionBackoff(serverIDs: serverIDs)
                do {
                    // Listing the selection is the reconnect attempt.
                    try await engine.refresh(ids.isEmpty ? [.root] : ids)
                    once.call { $0(nil) }
                } catch {
                    once.call { $0(ErrorMapping.nsError(error)) }
                }
            }

        case "io.moor.Moor.showInApp":
            return run(progress, once, cancel: { $0(Self.cancelledError) }) { engine in
                var serverID: UUID?
                for id in ids {
                    if let found = await engine.serverID(for: id) {
                        serverID = found
                        break
                    }
                }
                var components = URLComponents()
                components.scheme = "moor"
                components.host = "connection"
                if let serverID {
                    components.queryItems = [URLQueryItem(name: "id", value: serverID.uuidString)]
                }
                if let url = components.url {
                    await MainActor.run { _ = NSWorkspace.shared.open(url) }
                }
                once.call { $0(nil) }
            }

        default:
            completionHandler(ErrorMapping.nsError(SyncError.unsupported("Unknown action.")))
            return progress
        }
    }
}

/// Calls a completion handler at most once, whichever of success, failure
/// or cancellation gets there first.
final class Once<Handler>: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: Handler?

    init(_ handler: Handler) {
        self.handler = handler
    }

    func call(_ body: (Handler) -> Void) {
        let taken = lock.withLock { () -> Handler? in
            defer { handler = nil }
            return handler
        }
        if let taken { body(taken) }
    }
}

// MARK: - "Don't show again" for the alerts in Info.plist

extension FileProviderExtension: NSFileProviderUserInteractionSuppressing {
    /// Shared by every domain: turning an alert off in one server's folder
    /// turns it off everywhere, which is what "don't show again" suggests.
    private static let suppressedKey = "moor.suppressedInteractions"

    func setInteractionSuppressed(_ suppression: Bool, forIdentifier suppressionIdentifier: String) {
        let defaults = AppGroup.defaults
        var suppressed = Set(defaults.stringArray(forKey: Self.suppressedKey) ?? [])
        if suppression {
            suppressed.insert(suppressionIdentifier)
        } else {
            suppressed.remove(suppressionIdentifier)
        }
        defaults.set(suppressed.sorted(), forKey: Self.suppressedKey)
    }

    func isInteractionSuppressed(forIdentifier suppressionIdentifier: String) -> Bool {
        AppGroup.defaults.stringArray(forKey: Self.suppressedKey)?.contains(suppressionIdentifier) ?? false
    }
}
