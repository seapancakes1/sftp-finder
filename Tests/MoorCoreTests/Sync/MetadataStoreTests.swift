import XCTest
@testable import MoorCore

final class MetadataStoreTests: XCTestCase {
    typealias F = SyncTestFixtures
    var store: MetadataStore!
    var root: StoredItem!
    let server = F.server

    override func setUpWithError() throws {
        store = try MetadataStore(url: nil)
        root = try store.ensureServerRoot(serverID: server, path: "/srv")
    }

    // MARK: Helpers

    func dir(_ name: String, _ parent: String) -> RemoteItem {
        F.remote(name, parent: parent, kind: .directory, size: 0)
    }

    @discardableResult
    func mkdir(_ name: String, in parent: StoredItem) throws -> StoredItem {
        try store.upsert(parentRowID: parent.rowID, item: dir(name, parent.path))
    }

    @discardableResult
    func mkfile(_ name: String, in parent: StoredItem, size: Int64 = 1) throws -> StoredItem {
        try store.upsert(parentRowID: parent.rowID, item: F.remote(name, parent: parent.path, size: size))
    }

    func fresh(_ id: Int64) throws -> StoredItem {
        try XCTUnwrap(store.item(rowID: id))
    }

    // MARK: Folder activity

    func testFolderActivityRoundTrips() throws {
        let mods = try mkdir("mods", in: root)
        XCTAssertNil(try store.activity(rowID: mods.rowID))
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        try store.setActivity(rowID: mods.rowID, at: at)
        XCTAssertEqual(try store.activity(rowID: mods.rowID), at)
        XCTAssertNil(try store.activity(rowID: 999_999), "unknown rows have none")
    }

    func testVersionOneIndexesGainTheActivityColumn() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-store-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let mods: Int64
        do {
            let current = try MetadataStore(url: url)
            let root = try current.ensureServerRoot(serverID: server, path: "/srv")
            mods = try current.upsert(parentRowID: root.rowID, item: dir("mods", "/srv")).rowID
        }
        // Turn it back into a version 1 file.
        do {
            let db = try SQLiteDatabase(path: url.path)
            try db.execute("ALTER TABLE items DROP COLUMN active_at")
            try db.setUserVersion(1)
        }
        let migrated = try MetadataStore(url: url)
        XCTAssertNotNil(try migrated.item(rowID: mods), "items survive the migration")
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        try migrated.setActivity(rowID: mods, at: at)
        XCTAssertEqual(try migrated.activity(rowID: mods), at)
    }

    // MARK: ensureServerRoot / removeServer

    func testEnsureServerRootCreatesRoot() throws {
        XCTAssertEqual(root.path, "/srv")
        XCTAssertEqual(root.name, "srv")
        XCTAssertEqual(root.kind, .directory)
        XCTAssertNil(root.parentRowID)
        XCTAssertTrue(root.isServerRoot)
        XCTAssertFalse(root.isListed)
        XCTAssertEqual(try store.serverRoot(serverID: server), root)
        XCTAssertEqual(try store.serverIDs(), [server])
    }

    func testEnsureServerRootAtSlashIsNamedSlash() throws {
        let other = UUID()
        let r = try store.ensureServerRoot(serverID: other, path: "/")
        XCTAssertEqual(r.name, "/")
        XCTAssertEqual(r.path, "/")
    }

    func testEnsureServerRootIsIdempotentAndDoesNotJournal() throws {
        let before = try store.currentAnchor()
        let again = try store.ensureServerRoot(serverID: server, path: "/srv/")
        XCTAssertEqual(again, root)
        XCTAssertEqual(try store.currentAnchor(), before)
    }

    func testEnsureServerRootJournalsCreation() throws {
        let batch = try store.changes(since: SyncAnchor(epoch: store.epoch, sequence: 0), limit: 10)
        XCTAssertEqual(batch.upserted, [root])
    }

    func testEnsureServerRootPathChangeWipesChildren() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: a)
        try store.setListed(rowID: root.rowID, true, at: Date())
        let anchor = try store.currentAnchor()

        let moved = try store.ensureServerRoot(serverID: server, path: "/other/place")
        XCTAssertEqual(moved.rowID, root.rowID)
        XCTAssertEqual(moved.path, "/other/place")
        XCTAssertEqual(moved.name, "place")
        XCTAssertFalse(moved.isListed)
        XCTAssertNil(try store.item(rowID: a.rowID))
        XCTAssertNil(try store.item(rowID: b.rowID))
        XCTAssertEqual(try store.children(of: root.rowID), [])

        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), [a.rowID, b.rowID])
        XCTAssertEqual(batch.upserted.map(\.rowID), [root.rowID])
        XCTAssertFalse(batch.deleted.contains { $0.isServerRoot })
    }

    func testRemoveServerDeletesEverythingAndJournals() throws {
        let a = try mkdir("a", in: root)
        let f = try mkfile("f", in: a)
        let otherServer = UUID()
        let otherRoot = try store.ensureServerRoot(serverID: otherServer, path: "/x")
        let anchor = try store.currentAnchor()

        try store.removeServer(serverID: server)
        XCTAssertNil(try store.serverRoot(serverID: server))
        XCTAssertEqual(try store.serverIDs(), [otherServer])
        XCTAssertNotNil(try store.item(rowID: otherRoot.rowID))

        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), [root.rowID, a.rowID, f.rowID])
        XCTAssertEqual(batch.deleted.filter(\.isServerRoot).map(\.rowID), [root.rowID])
        XCTAssertTrue(batch.deleted.allSatisfy { $0.serverID == server })
        XCTAssertTrue(batch.upserted.isEmpty)
    }

    func testRemoveServerAfterReparentingMoves() throws {
        // Child ends up with a lower id than its new parent.
        let low = try mkdir("low", in: root)
        let newer = try mkdir("newer", in: root)
        try store.move(rowID: low.rowID, toParent: newer.rowID, newName: "low")
        try store.removeServer(serverID: server)
        XCTAssertEqual(try store.allItems(afterRowID: nil, limit: 100), [])
    }

    func testRowIDsAreNeverReused() throws {
        let a = try mkfile("a", in: root)
        try store.delete(rowID: a.rowID)
        let b = try mkfile("a", in: root)
        XCTAssertGreaterThan(b.rowID, a.rowID)
    }

    // MARK: applyListing

    func testFirstListing() throws {
        let entries = [F.remote("f.txt", parent: "/srv", size: 10), dir("sub", "/srv")]
        let changes = try store.applyListing(parentRowID: root.rowID, entries: entries, markListed: false, at: Date())
        XCTAssertEqual(changes.insertedRowIDs.count, 2)
        XCTAssertTrue(changes.updatedRowIDs.isEmpty && changes.deletedRowIDs.isEmpty)
        XCTAssertFalse(changes.isEmpty)

        let kids = try store.children(of: root.rowID)
        XCTAssertEqual(Set(kids.map(\.path)), ["/srv/f.txt", "/srv/sub"])
        let file = try XCTUnwrap(kids.first { $0.name == "f.txt" })
        XCTAssertEqual(file.size, 10)
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.parentRowID, root.rowID)
        XCTAssertEqual(file.serverID, server)
        XCTAssertEqual(file.modifiedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(file.permissions, 0o644)
        XCTAssertFalse(file.isListed)
        XCTAssertFalse(try fresh(root.rowID).isListed)
        XCTAssertEqual(try store.item(serverID: server, path: "/srv/f.txt"), file)
    }

    func testListingUnderSlashRootBuildsSingleSlashPaths() throws {
        let r = try store.ensureServerRoot(serverID: UUID(), path: "/")
        try store.applyListing(parentRowID: r.rowID, entries: [F.remote("x")], markListed: false, at: Date())
        XCTAssertEqual(try store.children(of: r.rowID).map(\.path), ["/x"])
    }

    func testMarkListed() throws {
        let date = Date(timeIntervalSince1970: 5_000)
        try store.applyListing(parentRowID: root.rowID, entries: [], markListed: true, at: date)
        let r = try fresh(root.rowID)
        XCTAssertTrue(r.isListed)
        XCTAssertEqual(r.listedAt, date)
    }

    func testEmptyApplyListingChangesIsEmptyAndDoesNotJournal() throws {
        try store.applyListing(parentRowID: root.rowID, entries: [F.remote("a", parent: "/srv")], markListed: true, at: Date())
        let anchor = try store.currentAnchor()
        let changes = try store.applyListing(parentRowID: root.rowID, entries: [F.remote("a", parent: "/srv")],
                                             markListed: true, at: Date())
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(try store.currentAnchor(), anchor)
    }

    func testSecondListingWithOneChangeOfEachKind() throws {
        try store.applyListing(parentRowID: root.rowID, entries: [
            F.remote("keep", parent: "/srv"), F.remote("change", parent: "/srv", size: 1), F.remote("gone", parent: "/srv"),
        ], markListed: true, at: Date())
        let before = try store.children(of: root.rowID)
        let ids = Dictionary(uniqueKeysWithValues: before.map { ($0.name, $0.rowID) })
        let anchor = try store.currentAnchor()

        let changes = try store.applyListing(parentRowID: root.rowID, entries: [
            F.remote("keep", parent: "/srv"), F.remote("change", parent: "/srv", size: 2), F.remote("new", parent: "/srv"),
        ], markListed: true, at: Date())

        XCTAssertEqual(changes.deletedRowIDs, [try XCTUnwrap(ids["gone"])])
        XCTAssertEqual(changes.updatedRowIDs, [try XCTUnwrap(ids["change"])])
        XCTAssertEqual(changes.insertedRowIDs.count, 1)
        XCTAssertNil(ids["new"])

        let after = try store.children(of: root.rowID)
        XCTAssertEqual(Set(after.map(\.name)), ["keep", "change", "new"])
        XCTAssertEqual(after.first { $0.name == "change" }?.size, 2)
        XCTAssertEqual(after.first { $0.name == "keep" }?.rowID, ids["keep"])

        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.upserted.map(\.name)), ["change", "new"])
        XCTAssertEqual(batch.deleted.map(\.rowID), [try XCTUnwrap(ids["gone"])])
    }

    func testKindChangeGetsNewRowID() throws {
        try store.applyListing(parentRowID: root.rowID, entries: [F.remote("x", parent: "/srv")], markListed: false, at: Date())
        let old = try XCTUnwrap(store.children(of: root.rowID).first)
        let changes = try store.applyListing(parentRowID: root.rowID, entries: [dir("x", "/srv")], markListed: false, at: Date())
        XCTAssertEqual(changes.deletedRowIDs, [old.rowID])
        XCTAssertEqual(changes.insertedRowIDs.count, 1)
        let new = try XCTUnwrap(store.children(of: root.rowID).first)
        XCTAssertNotEqual(new.rowID, old.rowID)
        XCTAssertEqual(new.kind, .directory)
    }

    func testListingIgnoresTemporaryFiles() throws {
        let temp = RemoteTempNaming.temporaryName(for: "a")
        let changes = try store.applyListing(parentRowID: root.rowID, entries: [F.remote(temp, parent: "/srv")],
                                             markListed: true, at: Date())
        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(try store.children(of: root.rowID), [])
    }

    func testListingDoesNotTouchOtherDirectories() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: root)
        try mkfile("inA", in: a)
        try store.applyListing(parentRowID: b.rowID, entries: [], markListed: true, at: Date())
        XCTAssertEqual(try store.children(of: a.rowID).count, 1)
    }

    func testDeletingDirectoryWithThreeLevelSubtreeJournalsEveryRow() throws {
        let l1 = try mkdir("l1", in: root)
        let l2 = try mkdir("l2", in: l1)
        let l3 = try mkdir("l3", in: l2)
        let f1 = try mkfile("f1", in: l1)
        let f2 = try mkfile("f2", in: l2)
        let f3 = try mkfile("f3", in: l3)
        let keep = try mkfile("keep", in: root)
        let anchor = try store.currentAnchor()

        let changes = try store.applyListing(parentRowID: root.rowID, entries: [F.remote("keep", parent: "/srv")],
                                             markListed: false, at: Date())
        let expected: Set<Int64> = [l1, l2, l3, f1, f2, f3].map(\.rowID).reduce(into: Set()) { $0.insert($1) }
        XCTAssertEqual(Set(changes.deletedRowIDs), expected)
        XCTAssertEqual(changes.deletedRowIDs.count, 6)

        for id in expected { XCTAssertNil(try store.item(rowID: id)) }
        XCTAssertNotNil(try store.item(rowID: keep.rowID))

        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), expected)
        XCTAssertEqual(batch.deleted.count, 6)
        XCTAssertTrue(batch.upserted.isEmpty)
    }

    func testApplyListingUnknownParentThrows() throws {
        XCTAssertThrowsError(try store.applyListing(parentRowID: 9_999, entries: [], markListed: true, at: Date())) {
            XCTAssertEqual($0 as? MetadataStoreError, .noSuchRow(9_999))
        }
    }

    func testApplyListingOnFileThrows() throws {
        let f = try mkfile("f", in: root)
        XCTAssertThrowsError(try store.applyListing(parentRowID: f.rowID, entries: [], markListed: false, at: Date())) {
            XCTAssertEqual($0 as? MetadataStoreError, .notADirectory(f.rowID))
        }
    }

    func testApplyListingRollsBackOnFailure() throws {
        // A listing is applied atomically: nothing sticks when the parent is invalid.
        let anchor = try store.currentAnchor()
        _ = try? store.applyListing(parentRowID: 9_999, entries: [F.remote("x")], markListed: true, at: Date())
        XCTAssertEqual(try store.currentAnchor(), anchor)
    }

    func testUnicodeNamesRoundTrip() throws {
        let name = "caf\u{e9} \u{2603} \u{1F600}.txt"
        try store.applyListing(parentRowID: root.rowID, entries: [F.remote(name, parent: "/srv")], markListed: false, at: Date())
        XCTAssertEqual(try store.children(of: root.rowID).first?.name, name)
        XCTAssertNotNil(try store.item(serverID: server, path: "/srv/" + name))
    }

    // MARK: upsert

    func testUpsertInsertsAndIsNoOpWhenUnchanged() throws {
        let a = try mkfile("a", in: root, size: 3)
        let anchor = try store.currentAnchor()
        let again = try mkfile("a", in: root, size: 3)
        XCTAssertEqual(again, a)
        XCTAssertEqual(try store.currentAnchor(), anchor)
    }

    func testUpsertUpdatesAndJournalsOnChange() throws {
        let a = try mkfile("a", in: root, size: 3)
        let anchor = try store.currentAnchor()
        let b = try mkfile("a", in: root, size: 4)
        XCTAssertEqual(b.rowID, a.rowID)
        XCTAssertEqual(b.size, 4)
        XCTAssertEqual(try store.changes(since: anchor, limit: 10).upserted.map(\.rowID), [a.rowID])
    }

    func testUpsertKindChangeReplacesRowAndSubtree() throws {
        let d = try mkdir("x", in: root)
        let inner = try mkfile("inner", in: d)
        let anchor = try store.currentAnchor()
        let f = try mkfile("x", in: root)
        XCTAssertNotEqual(f.rowID, d.rowID)
        XCTAssertEqual(f.kind, .file)
        XCTAssertNil(try store.item(rowID: inner.rowID))
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), [d.rowID, inner.rowID])
        XCTAssertEqual(batch.upserted.map(\.rowID), [f.rowID])
    }

    func testUpsertRejectsBadName() throws {
        XCTAssertThrowsError(try store.upsert(parentRowID: root.rowID, item: F.remote("a/b", parent: "/srv")))
    }

    // MARK: move

    func testRenameLeafKeepsRowID() throws {
        let f = try mkfile("old.txt", in: root, size: 5)
        let anchor = try store.currentAnchor()
        let moved = try store.move(rowID: f.rowID, toParent: root.rowID, newName: "new.txt")
        XCTAssertEqual(moved.rowID, f.rowID)
        XCTAssertEqual(moved.name, "new.txt")
        XCTAssertEqual(moved.path, "/srv/new.txt")
        XCTAssertEqual(moved.size, 5)
        XCTAssertNil(try store.item(serverID: server, path: "/srv/old.txt"))
        XCTAssertEqual(try store.item(serverID: server, path: "/srv/new.txt")?.rowID, f.rowID)
        let batch = try store.changes(since: anchor, limit: 10)
        XCTAssertEqual(batch.upserted.map(\.rowID), [f.rowID])
        XCTAssertTrue(batch.deleted.isEmpty)
    }

    func testMoveDirectoryWithDeepSubtree() throws {
        let src = try mkdir("src", in: root)
        let dst = try mkdir("dst", in: root)
        let d1 = try mkdir("d1", in: src)
        let d2 = try mkdir("d2", in: d1)
        let d3 = try mkdir("d3", in: d2)
        let f0 = try mkfile("f0", in: src)
        let f3 = try mkfile("f3", in: d3)
        let descendants = [d1, d2, d3, f0, f3]
        let anchor = try store.currentAnchor()

        let moved = try store.move(rowID: src.rowID, toParent: dst.rowID, newName: "renamed")
        XCTAssertEqual(moved.rowID, src.rowID)
        XCTAssertEqual(moved.parentRowID, dst.rowID)
        XCTAssertEqual(moved.path, "/srv/dst/renamed")

        let expectedPaths: [Int64: String] = [
            d1.rowID: "/srv/dst/renamed/d1",
            d2.rowID: "/srv/dst/renamed/d1/d2",
            d3.rowID: "/srv/dst/renamed/d1/d2/d3",
            f0.rowID: "/srv/dst/renamed/f0",
            f3.rowID: "/srv/dst/renamed/d1/d2/d3/f3",
        ]
        for old in descendants {
            let now = try fresh(old.rowID)
            XCTAssertEqual(now.path, expectedPaths[old.rowID])
            XCTAssertEqual(now.rowID, old.rowID)
            XCTAssertEqual(now.parentRowID, old.parentRowID, "descendants keep their parent")
            XCTAssertEqual(now.name, old.name)
            XCTAssertEqual(try store.item(serverID: server, path: now.path)?.rowID, old.rowID)
        }
        XCTAssertNil(try store.item(serverID: server, path: "/srv/src"))
        XCTAssertNil(try store.item(serverID: server, path: "/srv/src/d1"))

        // Only the moved row is journaled.
        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(batch.upserted.map(\.rowID), [src.rowID])
        XCTAssertTrue(batch.deleted.isEmpty)
    }

    func testMovePrefixCollision() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: a)               // /srv/a/b
        let bc = try mkdir("bc", in: a)             // /srv/a/bc
        let inB = try mkfile("x", in: b)
        let inBC = try mkfile("y", in: bc)
        let target = try mkdir("t", in: root)

        try store.move(rowID: b.rowID, toParent: target.rowID, newName: "b")
        XCTAssertEqual(try fresh(b.rowID).path, "/srv/t/b")
        XCTAssertEqual(try fresh(inB.rowID).path, "/srv/t/b/x")
        XCTAssertEqual(try fresh(bc.rowID).path, "/srv/a/bc")
        XCTAssertEqual(try fresh(inBC.rowID).path, "/srv/a/bc/y")
    }

    func testMoveWithRegexAndLikeMetacharactersInNames() throws {
        let weird = try mkdir("100%_done", in: root)
        let sibling = try mkdir("100%_doneX", in: root)
        let child = try mkfile("f", in: weird)
        let siblingChild = try mkfile("g", in: sibling)
        try store.move(rowID: weird.rowID, toParent: root.rowID, newName: "renamed")
        XCTAssertEqual(try fresh(child.rowID).path, "/srv/renamed/f")
        XCTAssertEqual(try fresh(siblingChild.rowID).path, "/srv/100%_doneX/g")
    }

    func testMoveWithNonBMPPathPrefix() throws {
        let emoji = try mkdir("\u{1F600}\u{e9}", in: root)
        let child = try mkfile("f", in: emoji)
        try store.move(rowID: emoji.rowID, toParent: root.rowID, newName: "plain")
        XCTAssertEqual(try fresh(child.rowID).path, "/srv/plain/f")
    }

    func testMoveOverwritesTargetRowAndSubtree() throws {
        let mover = try mkfile("mover", in: root, size: 1)
        let victim = try mkdir("victim", in: root)
        let victimChild = try mkfile("c", in: victim)
        let anchor = try store.currentAnchor()

        let moved = try store.move(rowID: mover.rowID, toParent: root.rowID, newName: "victim")
        XCTAssertEqual(moved.rowID, mover.rowID)
        XCTAssertEqual(moved.path, "/srv/victim")
        XCTAssertEqual(moved.kind, .file)
        XCTAssertNil(try store.item(rowID: victim.rowID))
        XCTAssertNil(try store.item(rowID: victimChild.rowID))

        let batch = try store.changes(since: anchor, limit: 100)
        XCTAssertEqual(Set(batch.deleted.map(\.rowID)), [victim.rowID, victimChild.rowID])
        XCTAssertEqual(batch.upserted.map(\.rowID), [mover.rowID])
    }

    func testMoveToSamePlaceIsNoOp() throws {
        let f = try mkfile("f", in: root)
        let anchor = try store.currentAnchor()
        let r = try store.move(rowID: f.rowID, toParent: root.rowID, newName: "f")
        XCTAssertEqual(r, f)
        XCTAssertEqual(try store.currentAnchor(), anchor)
    }

    func testMoveAcrossServersThrows() throws {
        let otherRoot = try store.ensureServerRoot(serverID: UUID(), path: "/o")
        let f = try mkfile("f", in: root)
        XCTAssertThrowsError(try store.move(rowID: f.rowID, toParent: otherRoot.rowID, newName: "f")) {
            XCTAssertEqual($0 as? MetadataStoreError, .crossServerMove)
        }
        XCTAssertEqual(try fresh(f.rowID), f)
    }

    func testMoveIntoOwnSubtreeThrows() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: a)
        XCTAssertThrowsError(try store.move(rowID: a.rowID, toParent: b.rowID, newName: "a"))
        XCTAssertThrowsError(try store.move(rowID: a.rowID, toParent: a.rowID, newName: "a2"))
        XCTAssertEqual(try fresh(a.rowID), a)
    }

    func testMoveOntoAncestorThrowsAndChangesNothing() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: a)
        let c = try mkfile("c", in: b)
        // Rename c to "b" inside a: would overwrite its own parent.
        XCTAssertThrowsError(try store.move(rowID: c.rowID, toParent: a.rowID, newName: "b"))
        XCTAssertNotNil(try store.item(rowID: b.rowID))
        XCTAssertEqual(try fresh(c.rowID), c)
    }

    func testMoveServerRootThrows() throws {
        let d = try mkdir("d", in: root)
        XCTAssertThrowsError(try store.move(rowID: root.rowID, toParent: d.rowID, newName: "x"))
    }

    func testMoveIntoFileThrows() throws {
        let f = try mkfile("f", in: root)
        let g = try mkfile("g", in: root)
        XCTAssertThrowsError(try store.move(rowID: g.rowID, toParent: f.rowID, newName: "g")) {
            XCTAssertEqual($0 as? MetadataStoreError, .notADirectory(f.rowID))
        }
    }

    func testMoveMissingRowThrows() throws {
        XCTAssertThrowsError(try store.move(rowID: 12_345, toParent: root.rowID, newName: "x")) {
            XCTAssertEqual($0 as? MetadataStoreError, .noSuchRow(12_345))
        }
    }

    // MARK: delete / listed / paging

    func testDeleteJournalsSubtree() throws {
        let d = try mkdir("d", in: root)
        let f = try mkfile("f", in: d)
        let anchor = try store.currentAnchor()
        try store.delete(rowID: d.rowID)
        XCTAssertEqual(Set(try store.changes(since: anchor, limit: 10).deleted.map(\.rowID)), [d.rowID, f.rowID])
        XCTAssertThrowsError(try store.delete(rowID: d.rowID))
    }

    func testListedDirectoriesOrderedOldestFirstAndFilteredByServer() throws {
        let a = try mkdir("a", in: root)
        let b = try mkdir("b", in: root)
        let c = try mkdir("c", in: root)
        let f = try mkfile("f", in: root)
        try store.setListed(rowID: a.rowID, true, at: Date(timeIntervalSince1970: 300))
        try store.setListed(rowID: b.rowID, true, at: Date(timeIntervalSince1970: 100))
        try store.setListed(rowID: f.rowID, true, at: Date(timeIntervalSince1970: 50))
        _ = c
        let otherRoot = try store.ensureServerRoot(serverID: UUID(), path: "/o")
        try store.setListed(rowID: otherRoot.rowID, true, at: Date(timeIntervalSince1970: 10))

        XCTAssertEqual(try store.listedDirectories(serverID: server).map(\.name), ["b", "a"])
        XCTAssertEqual(try store.listedDirectories(serverID: nil).map(\.name), ["o", "b", "a"])

        try store.setListed(rowID: b.rowID, false, at: nil)
        XCTAssertEqual(try store.listedDirectories(serverID: server).map(\.name), ["a"])
        XCTAssertNil(try fresh(b.rowID).listedAt)
    }

    func testAllItemsPaging() throws {
        for i in 0..<7 { try mkfile("f\(i)", in: root) }
        var collected: [StoredItem] = []
        var after: Int64? = nil
        var pages = 0
        while true {
            let page = try store.allItems(afterRowID: after, limit: 3)
            if page.isEmpty { break }
            pages += 1
            collected += page
            after = page.last?.rowID
        }
        XCTAssertEqual(collected.count, 8) // root + 7 files
        XCTAssertEqual(pages, 3)
        XCTAssertEqual(collected.map(\.rowID), collected.map(\.rowID).sorted())
        XCTAssertEqual(Set(collected.map(\.rowID)).count, 8)
    }

    // MARK: Performance

    func testApplyingFiveThousandEntryListingIsFast() throws {
        let entries = (0..<5_000).map { F.remote("file-\($0).dat", parent: "/srv", size: Int64($0)) }
        let start = Date()
        let changes = try store.applyListing(parentRowID: root.rowID, entries: entries, markListed: true, at: Date())
        let elapsed = Date().timeIntervalSince(start)
        print("applyListing(5000 new) took \(elapsed)s")
        XCTAssertEqual(changes.insertedRowIDs.count, 5_000)
        XCTAssertLessThan(elapsed, 3.0, "expected well under 1s; loose bound to avoid CI flakes")

        // Re-applying an identical listing (the common steady-state) should be cheaper still.
        let start2 = Date()
        let again = try store.applyListing(parentRowID: root.rowID, entries: entries, markListed: true, at: Date())
        let elapsed2 = Date().timeIntervalSince(start2)
        print("applyListing(5000 unchanged) took \(elapsed2)s")
        XCTAssertTrue(again.isEmpty)
        XCTAssertLessThan(elapsed2, 3.0)
    }

    // MARK: Identifiers across recreated stores

    func testNewStoresStartRowIDsAtRandomOffsets() throws {
        let other = try MetadataStore(url: nil)
        let otherRoot = try other.ensureServerRoot(serverID: server, path: "/srv")
        XCTAssertGreaterThan(root.rowID, Int64(1) << 32)
        XCTAssertGreaterThan(otherRoot.rowID, Int64(1) << 32)
        XCTAssertNotEqual(root.rowID, otherRoot.rowID, "a recreated index must not reuse identifiers")
        let next = try mkdir("world", in: root)
        XCTAssertEqual(next.rowID, root.rowID + 1)
    }

    func testReopenedStoreKeepsItsRowIDs() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-store-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try MetadataStore(url: url)
        let firstRoot = try first.ensureServerRoot(serverID: server, path: "/srv")
        let reopened = try MetadataStore(url: url)
        XCTAssertEqual(try reopened.serverRoot(serverID: server)?.rowID, firstRoot.rowID)
        let child = try reopened.upsert(parentRowID: firstRoot.rowID, item: dir("mods", "/srv"))
        XCTAssertEqual(child.rowID, firstRoot.rowID + 1)
    }
}
