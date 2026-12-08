import FileProvider
import UniformTypeIdentifiers
import MoorCore

/// `NSFileProviderItem` view of an engine `SyncItem`. All values, including
/// both version blobs, come from the engine, so this class adds no state.
final class FileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    /// Declared under `NSExtension.NSFileProviderDecorations` in Info.plist.
    static let offlineDecoration = NSFileProviderItemDecorationIdentifier("io.moor.Moor.decoration.server.failed")
    static let signInDecoration = NSFileProviderItemDecorationIdentifier("io.moor.Moor.decoration.server.signin")

    let item: SyncItem

    init(_ item: SyncItem) {
        self.item = item
    }

    var itemIdentifier: NSFileProviderItemIdentifier { Self.identifier(for: item.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { Self.identifier(for: item.parentID) }
    var filename: String { item.filename }

    var contentType: UTType {
        switch item.kind {
        case .root, .serverFolder, .directory:
            return .folder
        case .file:
            let ext = (item.filename as NSString).pathExtension
            return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
        case .brokenLink:
            return .data
        }
    }

    var documentSize: NSNumber? { item.size.map { NSNumber(value: $0) } }
    var contentModificationDate: Date? { item.modifiedAt }

    var capabilities: NSFileProviderItemCapabilities {
        var result: NSFileProviderItemCapabilities = []
        let caps = item.capabilities
        if caps.contains(.read) { result.insert(.allowsReading) }
        if caps.contains(.write) { result.insert(.allowsWriting) }
        if caps.contains(.rename) { result.insert(.allowsRenaming) }
        if caps.contains(.reparent) { result.insert(.allowsReparenting) }
        if caps.contains(.delete) { result.insert(.allowsDeleting) }
        if caps.contains(.addSubItems) { result.insert(.allowsAddingSubItems) }
        if caps.contains(.enumerate) { result.insert(.allowsContentEnumerating) }
        if caps.contains(.evict) { result.insert(.allowsEvicting) }
        return result
    }

    /// Files are evicted when a newer server version arrives. With the
    /// macOS default (`downloadLazily`) the system replaces a downloaded
    /// file's contents itself, but only about a minute later, and until
    /// then Finder shows and apps open the old version. An evicted file
    /// shows the new size and date at once and downloads the server's
    /// version when next opened. Files with unsynced local edits are never
    /// evicted (NSFileProviderItem.h). Folders inherit.
    var contentPolicy: NSFileProviderContentPolicy {
        item.kind == .file ? .downloadLazilyAndEvictOnRemoteUpdate : .inherited
    }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: item.contentVersion, metadataVersion: item.metadataVersion)
    }

    @objc var decorations: [NSFileProviderItemDecorationIdentifier]? {
        switch item.decoration {
        case .offline: return [Self.offlineDecoration]
        case .signInProblem: return [Self.signInDecoration]
        case nil: return nil
        }
    }

    /// The server's health under a key ending in ".inherited", so every item
    /// in the server sees it too (NSFileProviderItem.h). The Finder actions
    /// and alerts in Info.plist test it. Their predicates match on
    /// `@allValues`: subscripting a dictionary inside SUBQUERY throws.
    static let healthKey = "moorServer.inherited"

    var userInfo: [AnyHashable: Any]? {
        item.serverHealth.map { [Self.healthKey: $0.rawValue] }
    }

    // MARK: Identifier mapping

    static func identifier(for id: SyncItemID) -> NSFileProviderItemIdentifier {
        switch id {
        case .root: return .rootContainer
        case .workingSet: return .workingSet
        case .server, .row: return NSFileProviderItemIdentifier(id.rawValue)
        }
    }

    /// nil for identifiers the engine doesn't know, e.g. the trash.
    static func syncID(for identifier: NSFileProviderItemIdentifier) -> SyncItemID? {
        if identifier == .rootContainer { return .root }
        if identifier == .workingSet { return .workingSet }
        if identifier == .trashContainer { return nil }
        return SyncItemID(rawValue: identifier.rawValue)
    }
}
