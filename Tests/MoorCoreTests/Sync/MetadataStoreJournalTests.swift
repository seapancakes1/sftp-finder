import XCTest
@testable import MoorCore

final class MetadataStoreJournalTests: XCTestCase {
    typealias F = SyncTestFixtures
    var store: MetadataStore!
    var root: StoredItem!
    let server = F.server

    override func setUpWithError() throws {
        store = try MetadataStore(url: nil)
        root = try store.ensureServerRoot(serverID: server, path: "/srv")
    }

    @discardableResult
    func mkfile(_ name: String, size: Int64 = 1) throws -> StoredItem {
        try store.upsert(parentRowID: root.rowID, item: F.remote(name, parent: "/srv", size: size))
    }

    func zeroAnchor() -> SyncAnchor { SyncAnchor(epoch: store.epoch, sequence: 0) }

    // MARK: currentAnchor / changes

    func testFreshStoreAnchorIsAfterRootCreation() throws {
        let anchor = try store.currentAnchor()
        XCTAssertEqual(anchor.epoch, store.epoch)
        XCTAssertEqual(anchor.sequence, 1)
    }

    func testEmptyChanges() throws {
        let anchor = try store.currentAnchor()
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertTrue(batch.upserted.isEmpty)
        XCTAssertTrue(batch.deleted.isEmpty)
        XCTAssertFalse(batch.moreComing)
        XCTAssertEqual(batch.nextAnchor, anchor)
    }

    func testChangesReportsUpsertsAndAdvancesAnchor() throws {
        let anchor = try store.currentAnchor()
        let a = try mkfile("a")
        let b = try mkfile("b")
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertEqual(batch.upserted.map(\.rowID), [a.rowID, b.rowID])
        XCTAssertFalse(batch.moreComing)
        XCTAssertEqual(batch.nextAnchor, try store.currentAnchor())
        XCTAssertTrue(try store.changes(since: batch.nextAnchor, limit: 10).upserted.isEmpty)
    }

    func testPagingWithMoreComing() throws {
        let anchor = try store.currentAnchor()
        let items = try (0..<5).map { try mkfile("f\($0)") }

        var cursor = anchor
        var seen: [Int64] = []
        var pages = 0
        while true {
            let batch = try store.changes(since: cursor, limit: 2)
            pages += 1
            seen += batch.upserted.map(\.rowID)
            XCTAssertGreaterThan(batch.nextAnchor.sequence, cursor.sequence)
            cursor = batch.nextAnchor
            if !batch.moreComing { break }
            XCTAssertEqual(batch.upserted.count, 2)
        }
        XCTAssertEqual(pages, 3)
        XCTAssertEqual(seen, items.map(\.rowID))
        XCTAssertEqual(cursor, try store.currentAnchor())
    }

    func testExactPageBoundaryHasNoMoreComing() throws {
        let anchor = try store.currentAnchor()
        try mkfile("a")
        try mkfile("b")
        let batch = try store.changes(since: anchor, limit: 2)
        XCTAssertEqual(batch.upserted.count, 2)
        XCTAssertFalse(batch.moreComing)
    }

    func testNonPositiveLimitStillMakesProgress() throws {
        let anchor = try store.currentAnchor()
        try mkfile("a")
        let batch = try store.changes(since: anchor, limit: 0)
        XCTAssertEqual(batch.upserted.count, 1)
    }

    func testDedupeInsertUpdateDeleteYieldsOnlyDelete() throws {
        let anchor = try store.currentAnchor()
        let a = try mkfile("a", size: 1)
        try mkfile("a", size: 2)
        try store.delete(rowID: a.rowID)
        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertTrue(batch.upserted.isEmpty)
        XCTAssertEqual(batch.deleted, [DeletedRef(rowID: a.rowID, serverID: server, isServerRoot: false)])
    }

    func testDedupeInsertThenUpdateYieldsSingleUpsertWithLatestData() throws {
        let anchor = try store.currentAnchor()
        let a = try mkfile("a", size: 1)
        try mkfile("a", size: 2)
        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(batch.upserted.count, 1)
        XCTAssertEqual(batch.upserted.first?.rowID, a.rowID)
        XCTAssertEqual(batch.upserted.first?.size, 2)
    }

    func testUpsertOfSinceDeletedRowAcrossPagesIsReportedAsDelete() throws {
        let anchor = try store.currentAnchor()
        let a = try mkfile("a")
        try store.delete(rowID: a.rowID)
        // Page of 1 contains only the upsert; the row is already gone.
        let first = try store.changes(since: anchor, limit: 1)
        XCTAssertTrue(first.moreComing)
        XCTAssertTrue(first.upserted.isEmpty)
        XCTAssertEqual(first.deleted, [DeletedRef(rowID: a.rowID, serverID: server, isServerRoot: false)])
        let second = try store.changes(since: first.nextAnchor, limit: 1)
        XCTAssertEqual(second.deleted.map(\.rowID), [a.rowID])
        XCTAssertFalse(second.moreComing)
    }

    func testDeletedRootIsFlagged() throws {
        let anchor = try store.currentAnchor()
        try store.removeServer(serverID: server)
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertEqual(batch.deleted, [DeletedRef(rowID: root.rowID, serverID: server, isServerRoot: true)])
    }

    func testTouchProducesExactlyOneUpsert() throws {
        let a = try mkfile("a")
        let anchor = try store.currentAnchor()
        try store.touch(rowID: a.rowID)
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertEqual(batch.upserted, [a])
        XCTAssertTrue(batch.deleted.isEmpty)
        XCTAssertEqual(batch.nextAnchor.sequence, anchor.sequence + 1)
    }

    func testTouchServerRootAndUnknownRow() throws {
        let anchor = try store.currentAnchor()
        try store.touch(rowID: root.rowID)
        XCTAssertEqual(try store.changes(since: anchor, limit: 10).upserted, [root])
        // is_root is journaled: deleting the server afterwards flags the root.
        let a2 = try store.currentAnchor()
        try store.touch(rowID: root.rowID)
        try store.removeServer(serverID: server)
        let batch = try store.changes(since: a2, limit: 10)
        XCTAssertTrue(batch.deleted.contains(DeletedRef(rowID: root.rowID, serverID: server, isServerRoot: true)))
        XCTAssertThrowsError(try store.touch(rowID: 9_999)) {
            XCTAssertEqual($0 as? MetadataStoreError, .noSuchRow(9_999))
        }
    }

    func testDeleteRemovesAndJournalsEveryDescendant() throws {
        var parent = root!
        var ids: [Int64] = []
        var top: StoredItem?
        for i in 0..<4 {
            let d = try store.upsert(parentRowID: parent.rowID, item: F.remote("d\(i)", parent: parent.path, kind: .directory, size: 0))
            let f = try store.upsert(parentRowID: d.rowID, item: F.remote("f", parent: d.path))
            ids += [d.rowID, f.rowID]
            top = top ?? d
            parent = d
        }
        let anchor = try store.currentAnchor()
        try store.delete(rowID: try XCTUnwrap(top).rowID)
        for id in ids { XCTAssertNil(try store.item(rowID: id)) }
        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), Set(ids))
        XCTAssertEqual(batch.deleted.count, 8)
    }

    func testReplayFromZeroReconstructsState() throws {
        let a = try mkfile("a")
        let b = try mkfile("b")
        try store.delete(rowID: a.rowID)
        let batch = try store.changes(since: zeroAnchor(), limit: 100)
        XCTAssertEqual(Set(batch.upserted.map(\.rowID)), [root.rowID, b.rowID])
        XCTAssertEqual(batch.deleted.map(\.rowID), [a.rowID])
    }

    // MARK: Expiry

    func testEpochMismatchExpires() throws {
        let foreign = SyncAnchor(epoch: UUID(), sequence: 0)
        XCTAssertThrowsError(try store.changes(since: foreign, limit: 10)) {
            XCTAssertEqual($0 as? MetadataStoreError, .anchorExpired)
        }
    }

    func testAnchorFromTheFutureExpires() throws {
        let future = SyncAnchor(epoch: store.epoch, sequence: 10_000)
        XCTAssertThrowsError(try store.changes(since: future, limit: 10)) {
            XCTAssertEqual($0 as? MetadataStoreError, .anchorExpired)
        }
    }

    func testExpiryAfterCompaction() throws {
        for i in 0..<10 { try mkfile("f\(i)") }   // seq 1 (root) ... 11
        let old = SyncAnchor(epoch: store.epoch, sequence: 2)
        let boundary = SyncAnchor(epoch: store.epoch, sequence: 11 - 4)

        try store.compactJournal(keepingLast: 4)

        XCTAssertThrowsError(try store.changes(since: old, limit: 100)) {
            XCTAssertEqual($0 as? MetadataStoreError, .anchorExpired)
        }
        XCTAssertThrowsError(try store.changes(since: zeroAnchor(), limit: 100))
        // Exactly at the floor is still servable and yields the 4 retained entries.
        let batch = try store.changes(since: boundary, limit: 100)
        XCTAssertEqual(batch.upserted.count, 4)
        XCTAssertEqual(batch.nextAnchor, try store.currentAnchor())
        // The current anchor is still fine.
        XCTAssertTrue(try store.changes(since: try store.currentAnchor(), limit: 10).upserted.isEmpty)
    }

    func testCompactionToZeroKeepsAnchorMonotonic() throws {
        try mkfile("a")
        let before = try store.currentAnchor()
        try store.compactJournal(keepingLast: 0)
        XCTAssertEqual(try store.currentAnchor(), before)
        XCTAssertTrue(try store.changes(since: before, limit: 10).upserted.isEmpty)
        let b = try mkfile("b")
        let batch = try store.changes(since: before, limit: 10)
        XCTAssertEqual(batch.upserted.map(\.rowID), [b.rowID])
        XCTAssertEqual(batch.nextAnchor.sequence, before.sequence + 1)
    }

    func testCompactionWithLargeCountIsNoOp() throws {
        try mkfile("a")
        try store.compactJournal(keepingLast: 1_000)
        XCTAssertEqual(try store.changes(since: zeroAnchor(), limit: 10).upserted.count, 2)
    }

    func testCompactionNeverLowersFloor() throws {
        for i in 0..<10 { try mkfile("f\(i)") }
        try store.compactJournal(keepingLast: 3)
        try store.compactJournal(keepingLast: 100)
        XCTAssertThrowsError(try store.changes(since: SyncAnchor(epoch: store.epoch, sequence: 1), limit: 10))
    }


    // MARK: Persistence

    func testPersistenceAcrossReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-store-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let epoch: UUID
        let rootID: Int64
        let fileID: Int64
        let anchor: SyncAnchor
        do {
            let s = try MetadataStore(url: url)
            epoch = s.epoch
            let r = try s.ensureServerRoot(serverID: server, path: "/srv")
            rootID = r.rowID
            try s.applyListing(parentRowID: r.rowID, entries: [F.remote("a.txt", parent: "/srv", size: 42)],
                               markListed: true, at: Date(timeIntervalSince1970: 777))
            fileID = try XCTUnwrap(s.children(of: r.rowID).first).rowID
            anchor = try s.currentAnchor()
        }

        let reopened = try MetadataStore(url: url)
        XCTAssertEqual(reopened.epoch, epoch)
        XCTAssertEqual(try reopened.currentAnchor(), anchor)
        let r = try XCTUnwrap(reopened.serverRoot(serverID: server))
        XCTAssertEqual(r.rowID, rootID)
        XCTAssertTrue(r.isListed)
        XCTAssertEqual(r.listedAt, Date(timeIntervalSince1970: 777))
        let file = try XCTUnwrap(reopened.item(rowID: fileID))
        XCTAssertEqual(file.path, "/srv/a.txt")
        XCTAssertEqual(file.size, 42)
        XCTAssertEqual(try reopened.changes(since: SyncAnchor(epoch: epoch, sequence: 0), limit: 10).upserted.count, 2)

        // Ids continue from where they left off.
        let next = try reopened.upsert(parentRowID: rootID, item: F.remote("b", parent: "/srv"))
        XCTAssertGreaterThan(next.rowID, fileID)
    }

    func testEpochIsStableAcrossReopensAndDistinctPerFile() throws {
        let dir = FileManager.default.temporaryDirectory
        let u1 = dir.appendingPathComponent("moor-e1-\(UUID().uuidString).db")
        let u2 = dir.appendingPathComponent("moor-e2-\(UUID().uuidString).db")
        defer {
            for u in [u1, u2] { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: u.path + suffix) } }
        }
        let e1 = try MetadataStore(url: u1).epoch
        let e2 = try MetadataStore(url: u2).epoch
        XCTAssertNotEqual(e1, e2)
        XCTAssertEqual(try MetadataStore(url: u1).epoch, e1)
        XCTAssertEqual(try MetadataStore(url: u1).epoch, e1)
    }

    func testCompactionFloorPersistsAcrossReopen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-floor-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        do {
            let s = try MetadataStore(url: url)
            let r = try s.ensureServerRoot(serverID: server, path: "/srv")
            for i in 0..<6 { try s.upsert(parentRowID: r.rowID, item: F.remote("f\(i)", parent: "/srv")) }
            try s.compactJournal(keepingLast: 2)
        }
        let reopened = try MetadataStore(url: url)
        XCTAssertThrowsError(try reopened.changes(since: SyncAnchor(epoch: reopened.epoch, sequence: 0), limit: 10)) {
            XCTAssertEqual($0 as? MetadataStoreError, .anchorExpired)
        }
    }

    func testOpeningCorruptFileThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-corrupt-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0x42, count: 8192).write(to: url)
        XCTAssertThrowsError(try MetadataStore(url: url))
    }

    func testOpeningNewerSchemaThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-newer-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        do {
            let db = try SQLiteDatabase(path: url.path)
            try db.setUserVersion(99)
        }
        XCTAssertThrowsError(try MetadataStore(url: url)) {
            XCTAssertEqual($0 as? MetadataStoreError, .unsupportedSchema(99))
        }
    }

    func test_isNewOnlyWhenThisOpenCreatedTheIndex() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moor-new-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite")
        XCTAssertTrue(try MetadataStore(url: url).isNew)
        XCTAssertFalse(try MetadataStore(url: url).isNew)
        XCTAssertTrue(try MetadataStore(url: nil).isNew)
    }
}
