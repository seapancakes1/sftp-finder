import FileProvider
import os
import MoorCore

/// Lists one folder. In a replicated extension the system enumerates a
/// folder once, when it materializes it. Later changes reach it only through
/// the working set, so `enumerateChanges` here just reports the current
/// anchor.
final class ContainerEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: SyncItemID
    private let host: ExtensionHost
    private let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
    /// The listing from the first page, so later pages are a consistent slice.
    private let snapshot = OSAllocatedUnfairLock<[SyncItem]?>(initialState: nil)

    init(container: SyncItemID, host: ExtensionHost) {
        self.container = container
        self.host = host
    }

    func invalidate() {
        let running = tasks.withLock { tasks -> [Task<Void, Never>] in
            defer { tasks.removeAll() }
            return tasks
        }
        running.forEach { $0.cancel() }
    }

    private func run(_ body: @escaping @Sendable () async -> Void) {
        let task = Task { await body() }
        tasks.withLock { $0.append(task) }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let container = self.container
        let host = self.host
        let snapshot = self.snapshot
        let pageSize = max(observer.suggestedPageSize ?? 200, 50)
        run {
            do {
                let offset = PageCodec.offset(from: page)
                let items: [SyncItem]
                if offset > 0, let cached = snapshot.withLock({ $0 }) {
                    items = cached
                } else {
                    let engine = await host.ready()
                    items = try await engine.enumerateContainer(container)
                        .sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
                    snapshot.withLock { $0 = items }
                }
                let end = min(offset + pageSize, items.count)
                let slice = offset < end ? Array(items[offset..<end]) : []
                observer.didEnumerate(slice.map(FileProviderItem.init))
                observer.finishEnumerating(upTo: end < items.count ? PageCodec.page(offset: end) : nil)
            } catch {
                MoorLog.fileProvider.error("enumerate \(container.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                observer.finishEnumeratingWithError(ErrorMapping.nsError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let host = self.host
        run {
            do {
                let engine = await host.ready()
                let current = try await engine.currentAnchor()
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(current), moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(ErrorMapping.nsError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let host = self.host
        run {
            let engine = await host.ready()
            completionHandler((try? await engine.currentAnchor()).map { NSFileProviderSyncAnchor($0) })
        }
    }
}

/// The working set: every item the engine knows. Remote changes reach
/// Finder only through `enumerateChanges` here (see `signalEnumerator`
/// in NSFileProviderManager.h).
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let host: ExtensionHost
    private let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

    init(host: ExtensionHost) {
        self.host = host
    }

    func invalidate() {
        let running = tasks.withLock { tasks -> [Task<Void, Never>] in
            defer { tasks.removeAll() }
            return tasks
        }
        running.forEach { $0.cancel() }
    }

    private func run(_ body: @escaping @Sendable () async -> Void) {
        let task = Task { await body() }
        tasks.withLock { $0.append(task) }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let host = self.host
        let limit = max(observer.suggestedPageSize ?? 500, 100)
        run {
            do {
                await host.prepareForWorkingSet()
                let engine = await host.ready()
                let cursor = PageCodec.cursor(from: page)
                let result = try await engine.workingSetPage(after: cursor, limit: limit)
                observer.didEnumerate(result.items.map(FileProviderItem.init))
                observer.finishEnumerating(upTo: result.nextCursor.map(PageCodec.page(cursor:)))
            } catch {
                MoorLog.fileProvider.error("working set enumerateItems failed: \(String(describing: error), privacy: .public)")
                observer.finishEnumeratingWithError(ErrorMapping.nsError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let host = self.host
        let limit = max(observer.suggestedBatchSize ?? 500, 100)
        run {
            do {
                await host.prepareForWorkingSet()
                let engine = await host.ready()
                let changes = try await engine.changes(since: anchor.rawValue, limit: limit)
                MoorLog.sync.debug("working set changes: \(changes.updated.count, privacy: .public) updated, \(changes.deleted.count, privacy: .public) deleted")
                if !changes.deleted.isEmpty {
                    observer.didDeleteItems(withIdentifiers: changes.deleted.map(FileProviderItem.identifier(for:)))
                }
                if !changes.updated.isEmpty {
                    observer.didUpdate(changes.updated.map(FileProviderItem.init))
                }
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(changes.anchor), moreComing: changes.moreComing)
            } catch {
                if case SyncError.syncAnchorExpired = error {
                    MoorLog.fileProvider.info("working set anchor expired; system will re-enumerate")
                } else {
                    MoorLog.fileProvider.error("working set enumerateChanges failed: \(String(describing: error), privacy: .public)")
                }
                observer.finishEnumeratingWithError(ErrorMapping.nsError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let host = self.host
        run {
            let engine = await host.ready()
            completionHandler((try? await engine.currentAnchor()).map { NSFileProviderSyncAnchor($0) })
        }
    }
}

/// Encodes enumeration positions in `NSFileProviderPage` data. The
/// system's initial-page constants decode as the start.
enum PageCodec {
    private static let offsetTag: UInt8 = 0x4F // "O"
    private static let cursorTag: UInt8 = 0x43 // "C"

    static func page(offset: Int) -> NSFileProviderPage {
        NSFileProviderPage(encode(tag: offsetTag, Int64(offset)))
    }

    static func page(cursor: Int64) -> NSFileProviderPage {
        NSFileProviderPage(encode(tag: cursorTag, cursor))
    }

    static func offset(from page: NSFileProviderPage) -> Int {
        decode(page.rawValue, tag: offsetTag).map { Int(clamping: $0) } ?? 0
    }

    static func cursor(from page: NSFileProviderPage) -> Int64? {
        decode(page.rawValue, tag: cursorTag)
    }

    private static func encode(tag: UInt8, _ value: Int64) -> Data {
        var bigEndian = value.bigEndian
        return Data([tag]) + withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    private static func decode(_ data: Data, tag: UInt8) -> Int64? {
        let bytes = [UInt8](data)
        guard bytes.count == 9, bytes[0] == tag else { return nil }
        return bytes[1...].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
    }
}

/// Reads the system's materialized set and hands it to the engine, which
/// polls exactly those folders (see `materializedItemsDidChange` in
/// NSFileProviderReplicatedExtension.h).
enum MaterializedSetReader {
    static func refresh(manager: NSFileProviderManager, engine: SyncEngine) async {
        let enumerator = manager.enumeratorForMaterializedItems()
        defer { enumerator.invalidate() }
        var identifiers: [NSFileProviderItemIdentifier] = []
        var page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
        var pages = 0
        do {
            while pages < 1_000 {
                pages += 1
                let collector = PageCollector()
                let next = try await collector.collect(from: enumerator, page: page)
                identifiers += collector.identifiers
                guard let next else { break }
                page = next
            }
        } catch {
            MoorLog.fileProvider.error("materialized set enumeration failed: \(String(describing: error), privacy: .public)")
            return
        }
        let ids = Set(identifiers.compactMap(FileProviderItem.syncID(for:)))
        await engine.setMaterializedContainers(ids)
        MoorLog.fileProvider.info("materialized set: \(identifiers.count, privacy: .public) items")
    }
}

private final class PageCollector: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [NSFileProviderItemIdentifier] = []
    private var continuation: CheckedContinuation<NSFileProviderPage?, Error>?

    var identifiers: [NSFileProviderItemIdentifier] { lock.withLock { collected } }

    func collect(from enumerator: NSFileProviderEnumerator, page: NSFileProviderPage) async throws -> NSFileProviderPage? {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            enumerator.enumerateItems(for: self, startingAt: page)
        }
    }

    private func resume(_ result: Result<NSFileProviderPage?, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<NSFileProviderPage?, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock { collected += updatedItems.map(\.itemIdentifier) }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        resume(.success(nextPage))
    }

    func finishEnumeratingWithError(_ error: Error) {
        resume(.failure(error))
    }
}

/// The trash container, which Moor doesn't have (domains are registered with
/// trash syncing off). A system that still asks for it, e.g. for a domain
/// registered before that, gets an empty folder rather than an error: an
/// error here shows as "Moor encountered an error" over the whole location.
final class EmptyTrashEnumerator: NSObject, NSFileProviderEnumerator {
    private static let anchor = NSFileProviderSyncAnchor(Data("empty-trash".utf8))

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: Self.anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Self.anchor)
    }
}
