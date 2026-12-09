import Foundation

// MARK: - Public types

/// One remote object as the store knows it. `rowID` is the stable item
/// identifier: it survives renames and moves.
public struct StoredItem: Hashable, Sendable {
    public let rowID: Int64
    public let serverID: UUID
    public let parentRowID: Int64?
    public let name: String
    public let path: String
    public let kind: RemoteItemKind
    public let size: Int64
    public let modifiedAt: Date?
    public let permissions: UInt16?
    public let isListed: Bool
    public let listedAt: Date?

    public init(rowID: Int64, serverID: UUID, parentRowID: Int64?, name: String, path: String,
                kind: RemoteItemKind, size: Int64, modifiedAt: Date?, permissions: UInt16?,
                isListed: Bool, listedAt: Date?) {
        self.rowID = rowID
        self.serverID = serverID
        self.parentRowID = parentRowID
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
        self.isListed = isListed
        self.listedAt = listedAt
    }

    public var isServerRoot: Bool { parentRowID == nil }
}

public struct ListingChanges: Equatable, Sendable {
    public var insertedRowIDs: [Int64] = []
    public var updatedRowIDs: [Int64] = []
    public var deletedRowIDs: [Int64] = []

    public init(insertedRowIDs: [Int64] = [], updatedRowIDs: [Int64] = [], deletedRowIDs: [Int64] = []) {
        self.insertedRowIDs = insertedRowIDs
        self.updatedRowIDs = updatedRowIDs
        self.deletedRowIDs = deletedRowIDs
    }

    public var isEmpty: Bool {
        insertedRowIDs.isEmpty && updatedRowIDs.isEmpty && deletedRowIDs.isEmpty
    }
}

public struct DeletedRef: Hashable, Sendable {
    public let rowID: Int64
    public let serverID: UUID
    public let isServerRoot: Bool

    public init(rowID: Int64, serverID: UUID, isServerRoot: Bool) {
        self.rowID = rowID
        self.serverID = serverID
        self.isServerRoot = isServerRoot
    }
}

public struct ChangeBatch: Sendable {
    public let upserted: [StoredItem]
    public let deleted: [DeletedRef]
    public let nextAnchor: SyncAnchor
    public let moreComing: Bool

    public init(upserted: [StoredItem], deleted: [DeletedRef], nextAnchor: SyncAnchor, moreComing: Bool) {
        self.upserted = upserted
        self.deleted = deleted
        self.nextAnchor = nextAnchor
        self.moreComing = moreComing
    }
}

public enum MetadataStoreError: Error, Equatable {
    case noSuchRow(Int64)
    case notADirectory(Int64)
    case anchorExpired
    case invalidName(String)
    case invalidMove(String)
    case crossServerMove
    case corrupt(String)
    case unsupportedSchema(Int32)
}

// MARK: - MetadataStore

/// Per-domain SQLite store of remote metadata plus the change journal that
/// backs the working-set enumerator. Use from one actor/queue only.
public final class MetadataStore {
    /// 1: items, journal, meta. 2: items.active_at.
    private static let schemaVersion: Int32 = 2
    private static let floorKey = "journal_floor"
    private static let epochKey = "epoch"

    private enum Op: Int64 {
        case upsert = 0
        case delete = 1
    }

    private static let columns = "id, server, parent, name, path, kind, size, mtime, perms, listed, listed_at"

    private let db: SQLiteDatabase
    public let epoch: UUID
    /// True when this open created the index (first run, or it was deleted
    /// or recreated). The system may still hold items from an older one.
    public let isNew: Bool

    /// - Parameter url: database file, or nil for an in-memory store. Throws
    ///   if an existing file can't be opened or migrated; the caller is
    ///   expected to delete it and retry.
    public init(url: URL?) throws {
        let database = try SQLiteDatabase(path: url?.path)
        self.db = database
        try Self.migrate(database)
        (self.epoch, self.isNew) = try Self.loadOrCreateEpoch(database)
    }

    private static func migrate(_ db: SQLiteDatabase) throws {
        let version = try db.userVersion
        if version == schemaVersion { return }
        guard version == 0 || version == 1 else { throw MetadataStoreError.unsupportedSchema(version) }
        try db.transaction {
            if version == 1 {
                try addActivityColumn(db)
                return
            }
            try db.execute("""
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE items(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    server TEXT NOT NULL,
                    parent INTEGER REFERENCES items(id),
                    name TEXT NOT NULL,
                    path TEXT NOT NULL,
                    kind INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    mtime REAL,
                    perms INTEGER,
                    listed INTEGER NOT NULL DEFAULT 0,
                    listed_at REAL,
                    UNIQUE(server, path)
                );
                CREATE INDEX items_parent ON items(parent);
                CREATE INDEX items_server ON items(server);
                CREATE TABLE journal(
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    row INTEGER NOT NULL,
                    server TEXT NOT NULL,
                    is_root INTEGER NOT NULL,
                    op INTEGER NOT NULL
                );
                """)
            try addActivityColumn(db)
        }
    }

    /// When the user last did something in a folder. Kept so a restarted
    /// extension polls it at the same rate as before.
    private static func addActivityColumn(_ db: SQLiteDatabase) throws {
        try db.execute("ALTER TABLE items ADD COLUMN active_at REAL")
        try db.setUserVersion(schemaVersion)
    }

    private static func loadOrCreateEpoch(_ db: SQLiteDatabase) throws -> (epoch: UUID, created: Bool) {
        if let text = try db.scalarText("SELECT value FROM meta WHERE key = ?", [.text(epochKey)]) {
            guard let uuid = UUID(uuidString: text) else {
                throw MetadataStoreError.corrupt("epoch is not a UUID: \(text)")
            }
            return (uuid, false)
        }
        let fresh = UUID()
        try db.run("INSERT INTO meta(key, value) VALUES(?, ?)", [.text(epochKey), .text(fresh.uuidString)])
        // Item identifiers are row ids. Start each new store at a random
        // offset so a recreated index never hands out an identifier the
        // system still holds for some other item.
        if try db.scalarInt64("SELECT COUNT(*) FROM items") == 0 {
            let offset = Int64.random(in: (Int64(1) << 32)...(Int64(1) << 52))
            try db.run("DELETE FROM sqlite_sequence WHERE name = 'items'")
            try db.run("INSERT INTO sqlite_sequence(name, seq) VALUES('items', ?)", [.int(offset)])
        }
        return (fresh, true)
    }

    // MARK: - Row decoding

    private func decode(_ s: SQLiteStatement) throws -> StoredItem {
        guard let serverText = s.text(1), let serverID = UUID(uuidString: serverText) else {
            throw MetadataStoreError.corrupt("bad server id in row \(s.int64(0))")
        }
        return StoredItem(
            rowID: s.int64(0),
            serverID: serverID,
            parentRowID: s.optionalInt64(2),
            name: s.text(3) ?? "",
            path: s.text(4) ?? "",
            kind: RemoteItemKind(rawValue: Int(s.int64(5))) ?? .other,
            size: s.int64(6),
            modifiedAt: s.optionalDouble(7).map { Date(timeIntervalSince1970: $0) },
            permissions: s.optionalInt64(8).map { UInt16(truncatingIfNeeded: $0) },
            isListed: s.int64(9) != 0,
            listedAt: s.optionalDouble(10).map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func requireItem(_ rowID: Int64) throws -> StoredItem {
        guard let found = try item(rowID: rowID) else { throw MetadataStoreError.noSuchRow(rowID) }
        return found
    }

    private func requireDirectory(_ rowID: Int64) throws -> StoredItem {
        let found = try requireItem(rowID)
        guard found.kind == .directory else { throw MetadataStoreError.notADirectory(rowID) }
        return found
    }

    // MARK: - Reads

    public func serverIDs() throws -> [UUID] {
        try db.rows("SELECT DISTINCT server FROM items ORDER BY server") { $0.text(0) }
            .compactMap { $0.flatMap { UUID(uuidString: $0) } }
    }

    public func serverRoot(serverID: UUID) throws -> StoredItem? {
        try db.rows("SELECT \(Self.columns) FROM items WHERE server = ? AND parent IS NULL",
                    [.text(serverID.uuidString)], decode).first
    }

    public func item(rowID: Int64) throws -> StoredItem? {
        try db.rows("SELECT \(Self.columns) FROM items WHERE id = ?", [.int(rowID)], decode).first
    }

    public func item(serverID: UUID, path: String) throws -> StoredItem? {
        try db.rows("SELECT \(Self.columns) FROM items WHERE server = ? AND path = ?",
                    [.text(serverID.uuidString), .text(path)], decode).first
    }

    public func children(of rowID: Int64) throws -> [StoredItem] {
        try db.rows("SELECT \(Self.columns) FROM items WHERE parent = ? ORDER BY id", [.int(rowID)], decode)
    }

    public func listedDirectories(serverID: UUID?) throws -> [StoredItem] {
        if let serverID {
            return try db.rows("""
                SELECT \(Self.columns) FROM items
                WHERE kind = ? AND listed = 1 AND server = ? ORDER BY listed_at ASC, id ASC
                """, [.int(Int64(RemoteItemKind.directory.rawValue)), .text(serverID.uuidString)], decode)
        }
        return try db.rows("""
            SELECT \(Self.columns) FROM items
            WHERE kind = ? AND listed = 1 ORDER BY listed_at ASC, id ASC
            """, [.int(Int64(RemoteItemKind.directory.rawValue))], decode)
    }

    /// Pages all rows in row-ID order. Pass nil (or 0) for the first page,
    /// then the last returned `rowID`.
    public func allItems(afterRowID: Int64?, limit: Int) throws -> [StoredItem] {
        try db.rows("SELECT \(Self.columns) FROM items WHERE id > ? ORDER BY id LIMIT ?",
                    [.int(afterRowID ?? 0), .int(Int64(max(0, limit)))], decode)
    }

    // MARK: - Servers

    @discardableResult
    public func ensureServerRoot(serverID: UUID, path: String) throws -> StoredItem {
        let normalized = RemotePath.normalize(path)
        return try db.transaction {
            guard let existing = try serverRoot(serverID: serverID) else {
                let id = try insertRow(serverID: serverID, parentRowID: nil,
                                       name: RemotePath.filename(of: normalized), path: normalized,
                                       kind: .directory, size: 0, modifiedAt: nil, permissions: nil)
                try appendJournal(row: id, serverID: serverID, isRoot: true, op: .upsert)
                return try requireItem(id)
            }
            guard existing.path != normalized else { return existing }

            _ = try deleteSubtree(of: existing, includingSelf: false)
            try db.run("UPDATE items SET path = ?, name = ?, listed = 0, listed_at = NULL WHERE id = ?",
                       [.text(normalized), .text(RemotePath.filename(of: normalized)), .int(existing.rowID)])
            try appendJournal(row: existing.rowID, serverID: serverID, isRoot: true, op: .upsert)
            return try requireItem(existing.rowID)
        }
    }

    /// Deletes every row of the server, root included, journaling each.
    public func removeServer(serverID: UUID) throws {
        try db.transaction {
            let rows = try db.rows("SELECT id, parent IS NULL FROM items WHERE server = ? ORDER BY id",
                                   [.text(serverID.uuidString)]) { ($0.int64(0), $0.int64(1) != 0) }
            // Re-parenting by `move` means ids aren't topologically ordered;
            // let the FK check wait until commit.
            try db.execute("PRAGMA defer_foreign_keys = ON")
            for (id, isRoot) in rows {
                try appendJournal(row: id, serverID: serverID, isRoot: isRoot, op: .delete)
            }
            try db.run("DELETE FROM items WHERE server = ?", [.text(serverID.uuidString)])
        }
    }

    // MARK: - Listings

    @discardableResult
    public func applyListing(parentRowID: Int64, entries: [RemoteItem], markListed: Bool,
                             at date: Date = Date()) throws -> ListingChanges {
        try db.transaction {
            let parent = try requireDirectory(parentRowID)
            let diff = ListingDiff.diff(known: try children(of: parentRowID), fresh: entries)
            var changes = ListingChanges()

            // Deletes first: they free paths for re-inserted names.
            for stored in diff.removed {
                changes.deletedRowIDs.append(contentsOf: try deleteSubtree(of: stored, includingSelf: true))
            }
            for remote in diff.inserted {
                let id = try insertChild(of: parent, remote)
                try appendJournal(row: id, serverID: parent.serverID, isRoot: false, op: .upsert)
                changes.insertedRowIDs.append(id)
            }
            for (stored, remote) in diff.updated {
                try updateAttributes(stored.rowID, remote)
                try appendJournal(row: stored.rowID, serverID: stored.serverID, isRoot: false, op: .upsert)
                changes.updatedRowIDs.append(stored.rowID)
            }
            if markListed {
                try setListed(rowID: parentRowID, true, at: date)
            }
            return changes
        }
    }

    @discardableResult
    public func upsert(parentRowID: Int64, item remote: RemoteItem) throws -> StoredItem {
        try db.transaction {
            let parent = try requireDirectory(parentRowID)
            guard !ListingDiff.isInvalidName(remote.name) else {
                throw MetadataStoreError.invalidName(remote.name)
            }
            let path = RemotePath.appending(remote.name, to: parent.path)
            if let existing = try item(serverID: parent.serverID, path: path) {
                if existing.kind == remote.kind {
                    if ListingDiff.hasChanged(existing, remote) {
                        try updateAttributes(existing.rowID, remote)
                        try appendJournal(row: existing.rowID, serverID: existing.serverID, isRoot: false, op: .upsert)
                    }
                    return try requireItem(existing.rowID)
                }
                _ = try deleteSubtree(of: existing, includingSelf: true)
            }
            let id = try insertChild(of: parent, remote)
            try appendJournal(row: id, serverID: parent.serverID, isRoot: false, op: .upsert)
            return try requireItem(id)
        }
    }

    // MARK: - Move / delete

    @discardableResult
    public func move(rowID: Int64, toParent newParentRowID: Int64, newName: String) throws -> StoredItem {
        try db.transaction {
            let row = try requireItem(rowID)
            let newParent = try requireDirectory(newParentRowID)
            guard !row.isServerRoot else { throw MetadataStoreError.invalidMove("cannot move a server root") }
            guard row.serverID == newParent.serverID else { throw MetadataStoreError.crossServerMove }
            guard !ListingDiff.isInvalidName(newName) else { throw MetadataStoreError.invalidName(newName) }
            if try isSelfOrDescendant(newParent.rowID, of: row.rowID) {
                throw MetadataStoreError.invalidMove("cannot move an item into itself")
            }

            let newPath = RemotePath.appending(newName, to: newParent.path)
            if newPath == row.path && newParent.rowID == row.parentRowID && newName == row.name {
                return row
            }
            if let occupant = try item(serverID: row.serverID, path: newPath), occupant.rowID != row.rowID {
                if try isSelfOrDescendant(row.rowID, of: occupant.rowID) {
                    throw MetadataStoreError.invalidMove("target is an ancestor of the moved item")
                }
                _ = try deleteSubtree(of: occupant, includingSelf: true)
            }

            if newPath != row.path {
                // Descendants are found through parent links, so `/a/b` never
                // matches `/a/bc`. SQLite's substr counts code points.
                let oldPrefixLength = Int64(row.path.unicodeScalars.count)
                try db.run("""
                    UPDATE items SET path = ? || substr(path, ?)
                    WHERE id IN (
                        WITH RECURSIVE sub(id) AS (
                            SELECT id FROM items WHERE parent = ?
                            UNION ALL
                            SELECT i.id FROM items i JOIN sub ON i.parent = sub.id
                        ) SELECT id FROM sub
                    )
                    """, [.text(newPath), .int(oldPrefixLength + 1), .int(row.rowID)])
            }
            try db.run("UPDATE items SET parent = ?, name = ?, path = ? WHERE id = ?",
                       [.int(newParent.rowID), .text(newName), .text(newPath), .int(row.rowID)])
            try appendJournal(row: row.rowID, serverID: row.serverID, isRoot: false, op: .upsert)
            return try requireItem(row.rowID)
        }
    }

    public func delete(rowID: Int64) throws {
        try db.transaction {
            let row = try requireItem(rowID)
            _ = try deleteSubtree(of: row, includingSelf: true)
        }
    }

    /// Appends an upsert journal entry for an existing row and changes nothing
    /// else, so the working set re-reports the item (e.g. when derived
    /// presentation such as a health decoration changes).
    public func touch(rowID: Int64) throws {
        try db.transaction {
            let row = try requireItem(rowID)
            try appendJournal(row: row.rowID, serverID: row.serverID, isRoot: row.isServerRoot, op: .upsert)
        }
    }

    public func setListed(rowID: Int64, _ listed: Bool, at date: Date?) throws {
        try db.run("UPDATE items SET listed = ?, listed_at = ? WHERE id = ?",
                   [.int(listed ? 1 : 0), .double(listed ? date?.timeIntervalSince1970 : nil), .int(rowID)])
    }

    public func setActivity(rowID: Int64, at date: Date) throws {
        try db.run("UPDATE items SET active_at = ? WHERE id = ?", [.double(date.timeIntervalSince1970), .int(rowID)])
    }

    /// When the user last did something in this folder, if ever recorded.
    public func activity(rowID: Int64) throws -> Date? {
        let values = try db.rows("SELECT active_at FROM items WHERE id = ?", [.int(rowID)]) { row -> Date? in
            row.isNull(0) ? nil : Date(timeIntervalSince1970: row.double(0))
        }
        return values.first ?? nil
    }

    // MARK: - Journal

    public func currentAnchor() throws -> SyncAnchor {
        SyncAnchor(epoch: epoch, sequence: try maxSequence())
    }

    private func journalFloor() throws -> Int64 {
        guard let text = try db.scalarText("SELECT value FROM meta WHERE key = ?", [.text(Self.floorKey)]) else { return 0 }
        return Int64(text) ?? 0
    }

    /// Highest sequence ever issued that is still meaningful as an anchor.
    /// Never below the floor, so compacting away every entry doesn't rewind.
    private func maxSequence() throws -> Int64 {
        let maxSeq = try db.scalarInt64("SELECT MAX(seq) FROM journal") ?? 0
        return max(maxSeq, try journalFloor())
    }

    public func changes(since anchor: SyncAnchor, limit: Int) throws -> ChangeBatch {
        guard anchor.epoch == epoch else { throw MetadataStoreError.anchorExpired }
        let floor = try journalFloor()
        // An anchor ahead of the journal can't have come from this database's
        // history, so treat it as stale rather than waiting on it forever.
        guard anchor.sequence >= floor, anchor.sequence <= (try maxSequence()) else {
            throw MetadataStoreError.anchorExpired
        }

        let pageSize = max(1, limit)
        struct Entry { let seq: Int64; let row: Int64; let server: String; let isRoot: Bool; let op: Op }
        let fetched = try db.rows("""
            SELECT seq, row, server, is_root, op FROM journal WHERE seq > ? ORDER BY seq LIMIT ?
            """, [.int(anchor.sequence), .int(Int64(pageSize + 1))]) { s -> Entry in
            Entry(seq: s.int64(0), row: s.int64(1), server: s.text(2) ?? "",
                  isRoot: s.int64(3) != 0, op: Op(rawValue: s.int64(4)) ?? .upsert)
        }
        let moreComing = fetched.count > pageSize
        let page = Array(fetched.prefix(pageSize))
        guard let last = page.last else {
            return ChangeBatch(upserted: [], deleted: [], nextAnchor: anchor, moreComing: false)
        }

        // Latest op per row within the page, kept in order of that op.
        var latest: [Int64: Int] = [:]
        for (index, entry) in page.enumerated() { latest[entry.row] = index }

        var upserted: [StoredItem] = []
        var deleted: [DeletedRef] = []
        for (index, entry) in page.enumerated() where latest[entry.row] == index {
            guard let serverID = UUID(uuidString: entry.server) else {
                throw MetadataStoreError.corrupt("bad server id in journal seq \(entry.seq)")
            }
            if entry.op == .upsert, let current = try item(rowID: entry.row) {
                upserted.append(current)
            } else {
                deleted.append(DeletedRef(rowID: entry.row, serverID: serverID, isServerRoot: entry.isRoot))
            }
        }
        return ChangeBatch(upserted: upserted, deleted: deleted,
                           nextAnchor: SyncAnchor(epoch: epoch, sequence: last.seq),
                           moreComing: moreComing)
    }

    /// Drops all but the newest `count` journal entries. Anchors older than
    /// what remains then throw `anchorExpired`.
    public func compactJournal(keepingLast count: Int) throws {
        try db.transaction {
            let maxSeq = try maxSequence()
            let cutoff = maxSeq - Int64(max(0, count))
            guard cutoff > 0 else { return }
            try db.run("DELETE FROM journal WHERE seq <= ?", [.int(cutoff)])
            let newFloor = max(cutoff, try journalFloor())
            try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       [.text(Self.floorKey), .text(String(newFloor))])
        }
    }

    // MARK: - Internal helpers

    private func appendJournal(row: Int64, serverID: UUID, isRoot: Bool, op: Op) throws {
        try db.run("INSERT INTO journal(row, server, is_root, op) VALUES(?, ?, ?, ?)",
                   [.int(row), .text(serverID.uuidString), .int(isRoot ? 1 : 0), .int(op.rawValue)])
    }

    private func insertRow(serverID: UUID, parentRowID: Int64?, name: String, path: String, kind: RemoteItemKind,
                           size: Int64, modifiedAt: Date?, permissions: UInt16?) throws -> Int64 {
        try db.run("""
            INSERT INTO items(server, parent, name, path, kind, size, mtime, perms)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(serverID.uuidString), .int(parentRowID), .text(name), .text(path),
                  .int(Int64(kind.rawValue)), .int(size),
                  .double(modifiedAt?.timeIntervalSince1970),
                  .int(permissions.map { Int64($0) })])
        return db.lastInsertRowID
    }

    private func insertChild(of parent: StoredItem, _ remote: RemoteItem) throws -> Int64 {
        try insertRow(serverID: parent.serverID, parentRowID: parent.rowID, name: remote.name,
                      path: RemotePath.appending(remote.name, to: parent.path), kind: remote.kind,
                      size: remote.size, modifiedAt: remote.modifiedAt, permissions: remote.permissions)
    }

    private func updateAttributes(_ rowID: Int64, _ remote: RemoteItem) throws {
        try db.run("UPDATE items SET size = ?, mtime = ?, perms = ? WHERE id = ?",
                   [.int(remote.size), .double(remote.modifiedAt?.timeIntervalSince1970),
                    .int(remote.permissions.map { Int64($0) }), .int(rowID)])
    }

    /// True if `candidate` is `ancestor` or lies below it.
    private func isSelfOrDescendant(_ candidate: Int64, of ancestor: Int64) throws -> Bool {
        var current: Int64? = candidate
        var hops = 0
        while let id = current {
            if id == ancestor { return true }
            hops += 1
            guard hops < 100_000 else { throw MetadataStoreError.corrupt("parent cycle at row \(id)") }
            current = try db.scalarInt64("SELECT parent FROM items WHERE id = ?", [.int(id)])
        }
        return false
    }

    /// Deletes a row's descendants (and the row itself when asked), deepest
    /// first, journaling each. Returns the deleted row IDs.
    private func deleteSubtree(of root: StoredItem, includingSelf: Bool) throws -> [Int64] {
        let doomed = try db.rows("""
            WITH RECURSIVE sub(id, depth) AS (
                SELECT id, 0 FROM items WHERE id = ?
                UNION ALL
                SELECT i.id, sub.depth + 1 FROM items i JOIN sub ON i.parent = sub.id
            )
            SELECT i.id, i.server, i.parent IS NULL FROM sub JOIN items i ON i.id = sub.id
            WHERE sub.depth > 0 OR ?
            ORDER BY sub.depth DESC
            """, [.int(root.rowID), .int(includingSelf ? 1 : 0)]) { s in
            (s.int64(0), s.text(1) ?? "", s.int64(2) != 0)
        }
        var ids: [Int64] = []
        ids.reserveCapacity(doomed.count)
        for (id, server, isRoot) in doomed {
            guard let serverID = UUID(uuidString: server) else {
                throw MetadataStoreError.corrupt("bad server id in row \(id)")
            }
            try db.run("DELETE FROM items WHERE id = ?", [.int(id)])
            try appendJournal(row: id, serverID: serverID, isRoot: isRoot, op: .delete)
            ids.append(id)
        }
        return ids
    }
}
