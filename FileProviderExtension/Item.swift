import FileProvider
import UniformTypeIdentifiers
import MoorCore

/// Minimal NSFileProviderItem for Phase 3. Exposes the properties Finder cares
/// about on macOS. `contentType` is mandatory or items silently fail to appear.
/// `itemVersion` is also required by fileproviderd — missing it force-kills
/// the extension.
final class MoorFileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    /// Decorations declared in the FPE Info.plist under
    /// `NSExtension.NSFileProviderDecorations`. One per reachable
    /// `ConnectionStatusStore.Snapshot` state so Finder's corner badge
    /// reflects the live connection status (green check / spinning /
    /// warning). `.idle` returns nil — the server folder renders as a
    /// plain folder until the user runs Test Connection.
    static let connectedDecoration = NSFileProviderItemDecorationIdentifier("io.moor.Moor.decoration.server.connected")
    static let syncingDecoration = NSFileProviderItemDecorationIdentifier("io.moor.Moor.decoration.server.syncing")
    static let failedDecoration = NSFileProviderItemDecorationIdentifier("io.moor.Moor.decoration.server.failed")

    private static func decoration(for snapshot: ConnectionStatusStore.Snapshot) -> NSFileProviderItemDecorationIdentifier? {
        switch snapshot {
        case .connected: return connectedDecoration
        case .syncing:   return syncingDecoration
        case .failed:    return failedDecoration
        case .idle:      return nil
        }
    }

    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let capabilities: NSFileProviderItemCapabilities
    // `NSFileProviderItemDecorating.decorations` is an @objc protocol
    // requirement; making it explicitly @objc here rules out any
    // Swift-to-ObjC bridging surprise when fileproviderd asks for the
    // decoration array via KVC on the host side.
    @objc let decorations: [NSFileProviderItemDecorationIdentifier]?
    let childItemCount: NSNumber?
    // Surfaced to Finder's right-click activation predicates. We populate
    // `moorFreshness` (EnumerationTimestampStore.Freshness raw value) and
    // `moorConnectionID` on items that belong to a connection so bucketed
    // "last refreshed" labels and the "Last refresh info…" action can be
    // gated per-item. Explicitly @objc because NSPredicate evaluates via KVC
    // on the item object across the XPC boundary.
    @objc let userInfo: [AnyHashable: Any]?
    private let versionSeed: Data

    var itemVersion: NSFileProviderItemVersion {
        let contentBytes: Data = {
            if let modDate = contentModificationDate {
                var value = modDate.timeIntervalSince1970.bitPattern
                return withUnsafeBytes(of: &value) { Data($0) }
            }
            return versionSeed
        }()
        let metaSource = "\(itemIdentifier.rawValue)|\(filename)|\(documentSize?.int64Value ?? 0)"
        let metaBytes = Data(metaSource.utf8)
        return NSFileProviderItemVersion(contentVersion: contentBytes, metadataVersion: metaBytes)
    }

    init(
        itemIdentifier: NSFileProviderItemIdentifier,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        isDirectory: Bool,
        size: Int64?,
        modificationDate: Date?,
        childItemCount: Int? = nil,
        userInfo: [AnyHashable: Any]? = nil
    ) {
        self.itemIdentifier = itemIdentifier
        self.parentItemIdentifier = parentItemIdentifier
        self.filename = filename
        if isDirectory {
            self.contentType = .folder
            self.capabilities = [
                .allowsReading, .allowsWriting, .allowsReparenting,
                .allowsRenaming, .allowsDeleting, .allowsAddingSubItems,
                .allowsContentEnumerating
            ]
        } else {
            let ext = (filename as NSString).pathExtension
            self.contentType = UTType(filenameExtension: ext) ?? .data
            self.capabilities = [
                .allowsReading, .allowsWriting, .allowsReparenting,
                .allowsRenaming, .allowsDeleting
            ]
        }
        self.documentSize = size.map { NSNumber(value: $0) }
        self.contentModificationDate = modificationDate
        self.decorations = nil
        self.childItemCount = isDirectory ? childItemCount.map { NSNumber(value: $0) } : nil
        self.userInfo = userInfo
        self.versionSeed = Data([0])
        super.init()
    }

    init(
        itemIdentifier: NSFileProviderItemIdentifier,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        contentType: UTType,
        capabilities: NSFileProviderItemCapabilities,
        decorations: [NSFileProviderItemDecorationIdentifier]? = nil,
        userInfo: [AnyHashable: Any]? = nil,
        versionSeed: String
    ) {
        self.itemIdentifier = itemIdentifier
        self.parentItemIdentifier = parentItemIdentifier
        self.filename = filename
        self.contentType = contentType
        self.capabilities = capabilities
        self.documentSize = nil
        self.contentModificationDate = nil
        self.decorations = decorations
        self.childItemCount = nil
        self.userInfo = userInfo
        self.versionSeed = Data(versionSeed.utf8)
        super.init()
    }

    /// Item for a real remote file/folder hosted on a specific server.
    /// `childItemCount` is consulted only for directories — pass the cached
    /// entry count so Finder can render the "has content" icon variant
    /// without the user opening the folder first.
    static func forRemote(
        _ remote: RemoteFile,
        serverID: UUID,
        parent: NSFileProviderItemIdentifier,
        childItemCount: Int? = nil,
        timestampStore: EnumerationTimestampStore = EnumerationTimestampStore()
    ) -> MoorFileProviderItem {
        return MoorFileProviderItem(
            itemIdentifier: ItemLocation.file(serverID: serverID, path: remote.path).identifier,
            parentItemIdentifier: parent,
            filename: remote.name,
            isDirectory: remote.isDirectory,
            size: remote.size,
            modificationDate: remote.modifiedAt,
            childItemCount: childItemCount,
            userInfo: Self.userInfo(forConnection: serverID, timestampStore: timestampStore)
        )
    }

    /// Builds the `userInfo` dict consumed by right-click activation
    /// predicates. `moorConnectionID` is always set so the "Last refresh
    /// info…" action can scope to the item's connection; `moorFreshness` is
    /// set only when we have a recorded timestamp, so cold connections
    /// naturally hide every bucketed label.
    private static func userInfo(
        forConnection serverID: UUID,
        timestampStore: EnumerationTimestampStore
    ) -> [AnyHashable: Any] {
        var info: [AnyHashable: Any] = ["moorConnectionID": serverID.uuidString]
        let last = timestampStore.lastEnumerated(connectionID: serverID)
        if let bucket = EnumerationTimestampStore.bucket(for: last) {
            info["moorFreshness"] = bucket.rawValue
        }
        return info
    }

    /// The Moor domain root. Not user-renamable / non-deletable.
    static func moorRoot(displayName: String) -> MoorFileProviderItem {
        MoorFileProviderItem(
            itemIdentifier: .rootContainer,
            parentItemIdentifier: .rootContainer,
            filename: displayName,
            contentType: .folder,
            capabilities: [.allowsContentEnumerating, .allowsReading],
            versionSeed: "moor-root"
        )
    }

    /// A virtual folder representing a single saved connection. Contents of
    /// this folder come from SFTP listing the connection's default remote
    /// path. Picks the decoration matching the last status snapshot written
    /// to the shared `ConnectionStatusStore`, and folds the snapshot into
    /// `versionSeed` so fileproviderd treats a status change as new
    /// metadata and pushes the updated badge to Finder.
    static func serverFolder(
        for connection: ServerConnection,
        statusStore: ConnectionStatusStore = ConnectionStatusStore(),
        timestampStore: EnumerationTimestampStore = EnumerationTimestampStore()
    ) -> MoorFileProviderItem {
        let snapshot = statusStore.read(connectionID: connection.id)
        let decoration = Self.decoration(for: snapshot)
        let lastEnumerated = timestampStore.lastEnumerated(connectionID: connection.id)
        let bucket = EnumerationTimestampStore.bucket(for: lastEnumerated)
        MoorLog.fileProvider.info(
            "serverFolder nickname=\(connection.nickname, privacy: .public) snapshot=\(snapshot.rawValue, privacy: .public) decoration=\(decoration?.rawValue ?? "nil", privacy: .public) freshness=\(bucket?.rawValue ?? "none", privacy: .public)"
        )
        // Fold the bucket into the version seed so fileproviderd re-pushes the
        // item to Finder when the bucket flips (e.g. fresh → underFive), which
        // is what makes the right-click label shift categories without a
        // user-initiated re-enumeration.
        return MoorFileProviderItem(
            itemIdentifier: ItemLocation.serverRoot(serverID: connection.id).identifier,
            parentItemIdentifier: .rootContainer,
            filename: connection.nickname,
            contentType: .folder,
            capabilities: [
                .allowsReading, .allowsWriting, .allowsAddingSubItems,
                .allowsContentEnumerating
            ],
            decorations: decoration.map { [$0] },
            userInfo: Self.userInfo(forConnection: connection.id, timestampStore: timestampStore),
            versionSeed: "server:v11:\(snapshot.rawValue):\(bucket?.rawValue ?? "none"):\(connection.id.uuidString):\(connection.nickname)"
        )
    }
}
