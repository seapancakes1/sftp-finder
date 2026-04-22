import FileProvider
import UniformTypeIdentifiers
import MoorCore

/// Minimal NSFileProviderItem for Phase 3. Exposes the properties Finder actually
/// cares about on macOS; `contentType` in particular is mandatory or items
/// silently fail to appear in the window.
final class MoorFileProviderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let capabilities: NSFileProviderItemCapabilities

    init(
        itemIdentifier: NSFileProviderItemIdentifier,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        isDirectory: Bool,
        size: Int64?,
        modificationDate: Date?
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
        super.init()
    }

    static func forRemote(
        _ remote: RemoteFile,
        parent: NSFileProviderItemIdentifier
    ) -> MoorFileProviderItem {
        MoorFileProviderItem(
            itemIdentifier: RemotePath.identifier(for: remote.path),
            parentItemIdentifier: parent,
            filename: remote.name,
            isDirectory: remote.isDirectory,
            size: remote.size,
            modificationDate: remote.modifiedAt
        )
    }

    static func rootContainer(displayName: String) -> MoorFileProviderItem {
        let item = MoorFileProviderItem(
            itemIdentifier: .rootContainer,
            parentItemIdentifier: .rootContainer,
            filename: displayName,
            isDirectory: true,
            size: nil,
            modificationDate: nil
        )
        return item
    }
}
