import FileProvider
import UniformTypeIdentifiers
import MoorCore

/// Minimal NSFileProviderItem for Phase 3. Exposes the properties Finder cares
/// about on macOS. `contentType` is mandatory or items silently fail to appear.
/// `itemVersion` is also required by fileproviderd — missing it force-kills
/// the extension.
final class MoorFileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    /// Decoration declared in the FPE Info.plist under
    /// `NSExtension.NSFileProviderDecorations`. Applied to connection-root
    /// items so Finder overlays a drive glyph, visually separating servers
    /// from regular folders nested inside them.
    static let serverDecoration = NSFileProviderItemDecorationIdentifier("co.later.Moor.decoration.server")

    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let capabilities: NSFileProviderItemCapabilities
    let decorations: [NSFileProviderItemDecorationIdentifier]?
    let childItemCount: NSNumber?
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
        childItemCount: Int? = nil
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
        childItemCount: Int? = nil
    ) -> MoorFileProviderItem {
        MoorFileProviderItem(
            itemIdentifier: ItemLocation.file(serverID: serverID, path: remote.path).identifier,
            parentItemIdentifier: parent,
            filename: remote.name,
            isDirectory: remote.isDirectory,
            size: remote.size,
            modificationDate: remote.modifiedAt,
            childItemCount: childItemCount
        )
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
    /// this folder come from SFTP listing the connection's default remote path.
    static func serverFolder(for connection: ServerConnection) -> MoorFileProviderItem {
        MoorFileProviderItem(
            itemIdentifier: ItemLocation.serverRoot(serverID: connection.id).identifier,
            parentItemIdentifier: .rootContainer,
            filename: connection.nickname,
            contentType: .folder,
            capabilities: [
                .allowsReading, .allowsWriting, .allowsAddingSubItems,
                .allowsContentEnumerating
            ],
            decorations: [Self.serverDecoration],
            versionSeed: "server:v9:\(connection.id.uuidString):\(connection.nickname)"
        )
    }
}
