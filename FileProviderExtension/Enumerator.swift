import FileProvider
import MoorCore

typealias ClientFactory = @Sendable (UUID) async throws -> (any RemoteFileClient, ServerConnection)
typealias ConnectionsLookup = @Sendable () -> [ServerConnection]

/// Enumerates the Moor root (list of servers) or a specific directory on a
/// specific server. Re-lists on every call — change detection is a no-op;
/// Finder polls via `NSFileProviderManager.signalEnumerator`.
final class MoorEnumerator: NSObject, NSFileProviderEnumerator {
    private let containerItemIdentifier: NSFileProviderItemIdentifier
    private let container: ItemLocation
    private let connect: ClientFactory
    private let connectionsLookup: ConnectionsLookup

    init(
        containerItemIdentifier: NSFileProviderItemIdentifier,
        container: ItemLocation,
        connect: @escaping ClientFactory,
        connections: @escaping ConnectionsLookup
    ) {
        self.containerItemIdentifier = containerItemIdentifier
        self.container = container
        self.connect = connect
        self.connectionsLookup = connections
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        MoorLog.fileProvider.info("enumerateItems START id=\(self.containerItemIdentifier.rawValue, privacy: .public) location=\(String(describing: self.container), privacy: .public)")

        // Working set: return empty quickly. Used for "recently accessed" UI.
        if containerItemIdentifier == .workingSet {
            observer.didEnumerate([])
            observer.finishEnumerating(upTo: nil)
            return
        }

        switch container {
        case .moorRoot:
            // Top-level: list the saved connections as virtual folders.
            let servers = connectionsLookup()
            let items = servers.map { MoorFileProviderItem.serverFolder(for: $0) }
            MoorLog.fileProvider.info("enumerateItems: moorRoot returning \(items.count, privacy: .public) server folders")
            observer.didEnumerate(items)
            observer.finishEnumerating(upTo: nil)

        case .serverRoot(let serverID):
            enumerateRemote(serverID: serverID, remotePath: nil, observer: observer)

        case .file(let serverID, let path):
            enumerateRemote(serverID: serverID, remotePath: path, observer: observer)
        }
    }

    private func enumerateRemote(serverID: UUID, remotePath: String?, observer: NSFileProviderEnumerationObserver) {
        let container = self.container
        let parentIdentifier = containerItemIdentifier
        let connect = self.connect
        Task {
            do {
                MoorLog.fileProvider.info("enumerateItems: connecting to \(serverID.uuidString, privacy: .public)")
                let (client, connection) = try await connect(serverID)
                let path = remotePath ?? (connection.defaultRemotePath.map(RemotePath.normalize) ?? RemotePath.rootPath)
                MoorLog.fileProvider.info("enumerateItems: listDirectory(\(path, privacy: .public))")
                let entries = try await client.listDirectory(at: path)
                let items = entries.map { MoorFileProviderItem.forRemote($0, serverID: serverID, parent: parentIdentifier) }
                MoorLog.fileProvider.info("enumerateItems: returning \(items.count, privacy: .public) items")
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                MoorLog.fileProvider.error("enumerateItems FAILED location=\(String(describing: container), privacy: .public): \(String(describing: error), privacy: .public)")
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
