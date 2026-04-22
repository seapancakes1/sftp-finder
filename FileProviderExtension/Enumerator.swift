import FileProvider
import MoorCore

/// Re-lists the remote directory on every enumerateItems call. `enumerateChanges`
/// is a no-op — remote changes arrive via the Refresh button in the main app,
/// which invokes signalEnumerator on this domain.
final class MoorEnumerator: NSObject, NSFileProviderEnumerator {
    private let containerItemIdentifier: NSFileProviderItemIdentifier
    private let remotePath: String
    private let connect: @Sendable () async throws -> SFTPClientCitadel

    init(
        containerItemIdentifier: NSFileProviderItemIdentifier,
        remotePath: String,
        connect: @escaping @Sendable () async throws -> SFTPClientCitadel
    ) {
        self.containerItemIdentifier = containerItemIdentifier
        self.remotePath = remotePath
        self.connect = connect
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let container = containerItemIdentifier
        let path = remotePath
        let connect = self.connect
        Task {
            do {
                let client = try await connect()
                let entries = try await client.listDirectory(at: path)
                let items = entries.map { MoorFileProviderItem.forRemote($0, parent: container) }
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(FileProviderErrorMapper.map(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: syncAnchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data("v1".utf8)))
    }
}
