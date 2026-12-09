import XCTest
@testable import MoorCore

enum SyncTestFixtures {
    static let server = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    static func remote(_ name: String, parent: String = "/", kind: RemoteItemKind = .file, size: Int64 = 1,
                       mtime: TimeInterval? = 1_000, perms: UInt16? = 0o644) -> RemoteItem {
        RemoteItem(path: RemotePath.appending(name, to: parent), name: name, kind: kind, size: size,
                   modifiedAt: mtime.map { Date(timeIntervalSince1970: $0) }, permissions: perms)
    }

    static func stored(_ name: String, id: Int64 = 1, kind: RemoteItemKind = .file, size: Int64 = 1,
                       mtime: TimeInterval? = 1_000, perms: UInt16? = 0o644) -> StoredItem {
        StoredItem(rowID: id, serverID: server, parentRowID: 0, name: name, path: "/" + name, kind: kind,
                   size: size, modifiedAt: mtime.map { Date(timeIntervalSince1970: $0) }, permissions: perms,
                   isListed: false, listedAt: nil)
    }
}

final class ListingDiffTests: XCTestCase {
    typealias F = SyncTestFixtures

    func testInsert() {
        let diff = ListingDiff.diff(known: [], fresh: [F.remote("a"), F.remote("b")])
        XCTAssertEqual(diff.inserted.map(\.name), ["a", "b"])
        XCTAssertTrue(diff.updated.isEmpty && diff.unchanged.isEmpty && diff.removed.isEmpty)
    }

    func testUnchanged() {
        let diff = ListingDiff.diff(known: [F.stored("a")], fresh: [F.remote("a")])
        XCTAssertTrue(diff.isEmpty)
        XCTAssertEqual(diff.unchanged.map(\.name), ["a"])
    }

    func testRemoved() {
        let diff = ListingDiff.diff(known: [F.stored("a"), F.stored("b", id: 2)], fresh: [F.remote("a")])
        XCTAssertEqual(diff.removed.map(\.name), ["b"])
        XCTAssertEqual(diff.unchanged.map(\.name), ["a"])
    }

    func testUpdatedBySizeMtimeAndPermissions() {
        let known = [F.stored("size", id: 1), F.stored("mtime", id: 2), F.stored("perms", id: 3)]
        let fresh = [F.remote("size", size: 99), F.remote("mtime", mtime: 2_000), F.remote("perms", perms: 0o600)]
        let diff = ListingDiff.diff(known: known, fresh: fresh)
        XCTAssertEqual(diff.updated.map { $0.0.name }, ["size", "mtime", "perms"])
        XCTAssertEqual(diff.updated.map { $0.1.name }, ["size", "mtime", "perms"])
        XCTAssertTrue(diff.inserted.isEmpty && diff.removed.isEmpty && diff.unchanged.isEmpty)
    }

    func testMtimeComparedAtWholeSeconds() {
        let known = [F.stored("a", mtime: 1_000.0)]
        XCTAssertTrue(ListingDiff.diff(known: known, fresh: [F.remote("a", mtime: 1_000.4)]).updated.isEmpty)
        XCTAssertEqual(ListingDiff.diff(known: known, fresh: [F.remote("a", mtime: 1_001)]).updated.count, 1)
    }

    func testNilVersusPresentMtimeAndPermsDiffer() {
        XCTAssertEqual(ListingDiff.diff(known: [F.stored("a", mtime: nil)], fresh: [F.remote("a")]).updated.count, 1)
        XCTAssertEqual(ListingDiff.diff(known: [F.stored("a")], fresh: [F.remote("a", perms: nil)]).updated.count, 1)
        XCTAssertTrue(ListingDiff.diff(known: [F.stored("a", mtime: nil, perms: nil)],
                                       fresh: [F.remote("a", mtime: nil, perms: nil)]).updated.isEmpty)
    }

    func testKindChangeIsRemovedPlusInserted() {
        let diff = ListingDiff.diff(known: [F.stored("x", kind: .file)], fresh: [F.remote("x", kind: .directory)])
        XCTAssertEqual(diff.removed.map(\.name), ["x"])
        XCTAssertEqual(diff.inserted.map(\.name), ["x"])
        XCTAssertEqual(diff.inserted.first?.kind, .directory)
        XCTAssertTrue(diff.updated.isEmpty && diff.unchanged.isEmpty)
    }

    func testTemporaryFilesIgnoredOnBothSides() {
        let temp = RemoteTempNaming.temporaryName(for: "doc.txt")
        let other = RemoteTempNaming.temporaryName(for: "old.txt")
        let diff = ListingDiff.diff(known: [F.stored(other, id: 5)], fresh: [F.remote(temp), F.remote("doc.txt")])
        XCTAssertEqual(diff.inserted.map(\.name), ["doc.txt"])
        XCTAssertTrue(diff.removed.isEmpty)
        XCTAssertTrue(diff.unchanged.isEmpty)
    }

    func testNamesAreCaseSensitive() {
        let diff = ListingDiff.diff(known: [F.stored("File.txt")], fresh: [F.remote("file.txt")])
        XCTAssertEqual(diff.removed.map(\.name), ["File.txt"])
        XCTAssertEqual(diff.inserted.map(\.name), ["file.txt"])
    }

    func testInvalidFreshNamesIgnored() {
        let fresh = [F.remote("."), F.remote(".."), RemoteItem(path: "/x", name: "", kind: .file, size: 0, modifiedAt: nil, permissions: nil),
                     RemoteItem(path: "/a/b", name: "a/b", kind: .file, size: 0, modifiedAt: nil, permissions: nil), F.remote("ok")]
        XCTAssertEqual(ListingDiff.diff(known: [], fresh: fresh).inserted.map(\.name), ["ok"])
    }

    func testDuplicateFreshNamesLastWins() {
        let diff = ListingDiff.diff(known: [], fresh: [F.remote("a", size: 1), F.remote("a", size: 2)])
        XCTAssertEqual(diff.inserted.count, 1)
        XCTAssertEqual(diff.inserted.first?.size, 2)
    }

    func testMixedScenario() {
        let known = [F.stored("keep", id: 1), F.stored("change", id: 2), F.stored("gone", id: 3)]
        let fresh = [F.remote("keep"), F.remote("change", size: 5), F.remote("new")]
        let diff = ListingDiff.diff(known: known, fresh: fresh)
        XCTAssertEqual(diff.unchanged.map(\.name), ["keep"])
        XCTAssertEqual(diff.updated.map { $0.0.name }, ["change"])
        XCTAssertEqual(diff.removed.map(\.name), ["gone"])
        XCTAssertEqual(diff.inserted.map(\.name), ["new"])
    }
}
