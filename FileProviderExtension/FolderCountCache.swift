import Foundation
import os

/// In-memory cache of remote directory child counts, keyed by (serverID,
/// absolute path). Populated whenever the enumerator successfully lists a
/// directory, and read when the enumerator emits child folder items so the
/// resulting `NSFileProviderItem` can carry a `childItemCount`. That tells
/// Finder to render a folder as empty vs. non-empty without the user having
/// to navigate into it first.
///
/// Scope is deliberately narrow: cache-only population (option 2 in the
/// design discussion). Folders the user has never visited stay blank; there's
/// no speculative fan-out probing. Entries live as long as the extension
/// process does and are invalidated on any mutation inside a directory.
final class FolderCountCache: @unchecked Sendable {
    struct Key: Hashable {
        let serverID: UUID
        let path: String
    }

    private let storage = OSAllocatedUnfairLock<[Key: Int]>(initialState: [:])

    func count(serverID: UUID, path: String) -> Int? {
        storage.withLock { $0[Key(serverID: serverID, path: path)] }
    }

    func record(serverID: UUID, path: String, count: Int) {
        storage.withLock { $0[Key(serverID: serverID, path: path)] = count }
    }

    func invalidate(serverID: UUID, path: String) {
        _ = storage.withLock { $0.removeValue(forKey: Key(serverID: serverID, path: path)) }
    }
}
