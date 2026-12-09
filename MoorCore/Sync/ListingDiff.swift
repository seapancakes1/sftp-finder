import Foundation

/// The difference between what the store knows about a directory's children
/// and a fresh server listing.
public struct ListingDiff: Sendable {
    public var inserted: [RemoteItem]
    public var updated: [(StoredItem, RemoteItem)]
    public var unchanged: [StoredItem]
    public var removed: [StoredItem]

    public var isEmpty: Bool { inserted.isEmpty && updated.isEmpty && removed.isEmpty }

    /// True for names that can never be a real child: empty, `.`/`..`, or
    /// containing a slash. Such entries are ignored on the fresh side.
    static func isInvalidName(_ name: String) -> Bool {
        name.isEmpty || name == "." || name == ".." || name.contains("/")
    }

    /// Whether `stored` differs from `remote` in kind, size, modification
    /// time (whole seconds) or permissions.
    static func hasChanged(_ stored: StoredItem, _ remote: RemoteItem) -> Bool {
        stored.kind != remote.kind
            || stored.size != remote.size
            || stored.permissions != remote.permissions
            || wholeSeconds(stored.modifiedAt) != wholeSeconds(remote.modifiedAt)
    }

    static func wholeSeconds(_ date: Date?) -> Int64? {
        date.map { Int64($0.timeIntervalSince1970.rounded()) }
    }

    /// Matches by exact (case-sensitive) name. Upload temporaries are ignored
    /// on both sides. A kind change is reported as removed plus inserted so an
    /// identifier never changes kind. If `fresh` repeats a name, the last
    /// occurrence wins.
    public static func diff(known: [StoredItem], fresh: [RemoteItem]) -> ListingDiff {
        var freshByName: [String: RemoteItem] = [:]
        var freshOrder: [String] = []
        for item in fresh {
            guard !isInvalidName(item.name), !RemoteTempNaming.isTemporary(item.name) else { continue }
            if freshByName.updateValue(item, forKey: item.name) == nil {
                freshOrder.append(item.name)
            }
        }

        var result = ListingDiff(inserted: [], updated: [], unchanged: [], removed: [])
        var matchedNames = Set<String>()

        for stored in known where !RemoteTempNaming.isTemporary(stored.name) {
            guard let remote = freshByName[stored.name] else {
                result.removed.append(stored)
                continue
            }
            if remote.kind != stored.kind {
                result.removed.append(stored)
                // Name stays unmatched, so the remote shows up as inserted below.
                continue
            }
            matchedNames.insert(stored.name)
            if hasChanged(stored, remote) {
                result.updated.append((stored, remote))
            } else {
                result.unchanged.append(stored)
            }
        }

        for name in freshOrder where !matchedNames.contains(name) {
            if let remote = freshByName[name] { result.inserted.append(remote) }
        }
        return result
    }
}
