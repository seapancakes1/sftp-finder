import XCTest
@testable import MoorCore

final class SyncFailureStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "moor.sync.failures.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testEmptyByDefault() {
        let store = SyncFailureStore(defaults: defaults)
        XCTAssertEqual(store.failures(connectionID: UUID()), [])
    }

    func testRoundTripRecordAndRead() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        let failure = SyncFailure(
            kind: .create,
            path: "/srv/world/level.dat",
            filename: "level.dat",
            reason: "Network unreachable",
            at: Date(timeIntervalSince1970: 1_714_000_000)
        )
        store.record(failure, connectionID: connection)
        let read = store.failures(connectionID: connection)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(read.first, failure)
    }

    func testRecordPreservesOrderAndAccumulates() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        let a = SyncFailure(kind: .create, path: "/a", filename: "a", reason: "r1", at: Date(timeIntervalSince1970: 1))
        let b = SyncFailure(kind: .modify, path: "/b", filename: "b", reason: "r2", at: Date(timeIntervalSince1970: 2))
        let c = SyncFailure(kind: .delete, path: "/c", filename: "c", reason: "r3", at: Date(timeIntervalSince1970: 3))
        store.record(a, connectionID: connection)
        store.record(b, connectionID: connection)
        store.record(c, connectionID: connection)
        let read = store.failures(connectionID: connection)
        XCTAssertEqual(read.map(\.id), [a.id, b.id, c.id])
    }

    func testCapAtPerConnectionLimit() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        let count = SyncFailureStore.perConnectionCap + 5
        for i in 0..<count {
            store.record(
                SyncFailure(kind: .create, path: "/f\(i)", filename: "f\(i)", reason: "r"),
                connectionID: connection
            )
        }
        let read = store.failures(connectionID: connection)
        XCTAssertEqual(read.count, SyncFailureStore.perConnectionCap)
        // Oldest 5 rolled off — first kept entry should be #5.
        XCTAssertEqual(read.first?.filename, "f5")
        XCTAssertEqual(read.last?.filename, "f\(count - 1)")
    }

    func testClearSpecificFailureLeavesOthers() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        let a = SyncFailure(kind: .create, path: "/a", filename: "a", reason: "r")
        let b = SyncFailure(kind: .modify, path: "/b", filename: "b", reason: "r")
        store.record(a, connectionID: connection)
        store.record(b, connectionID: connection)
        store.clear(failureID: a.id, connectionID: connection)
        let read = store.failures(connectionID: connection)
        XCTAssertEqual(read.map(\.id), [b.id])
    }

    func testClearAllRemovesEverythingForConnection() {
        let store = SyncFailureStore(defaults: defaults)
        let a = UUID()
        let b = UUID()
        store.record(SyncFailure(kind: .create, path: "/x", filename: "x", reason: "r"), connectionID: a)
        store.record(SyncFailure(kind: .create, path: "/y", filename: "y", reason: "r"), connectionID: b)
        store.clearAll(connectionID: a)
        XCTAssertTrue(store.failures(connectionID: a).isEmpty)
        XCTAssertEqual(store.failures(connectionID: b).count, 1)
    }

    func testKindVerbLabels() {
        XCTAssertEqual(SyncFailure.Kind.create.verb, "Upload")
        XCTAssertEqual(SyncFailure.Kind.modify.verb, "Update")
        XCTAssertEqual(SyncFailure.Kind.rename.verb, "Rename")
        XCTAssertEqual(SyncFailure.Kind.delete.verb, "Delete")
    }

    func testRecordReplacesSamePathAndKind() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        store.record(SyncFailure(kind: .create, path: "/a.txt", filename: "a.txt", reason: "one"), connectionID: connection)
        store.record(SyncFailure(kind: .create, path: "/a.txt", filename: "a.txt", reason: "two"), connectionID: connection)
        store.record(SyncFailure(kind: .delete, path: "/a.txt", filename: "a.txt", reason: "three"), connectionID: connection)
        XCTAssertEqual(store.failures(connectionID: connection).map(\.reason), ["two", "three"])
    }

    func testClearPathKeepsConflictNotices() {
        let store = SyncFailureStore(defaults: defaults)
        let connection = UUID()
        store.record(SyncFailure(kind: .modify, path: "/a.txt", filename: "a.txt", reason: "denied"), connectionID: connection)
        store.record(SyncFailure(kind: .conflict, path: "/a.txt", filename: "a.txt", reason: "both"), connectionID: connection)
        store.record(SyncFailure(kind: .create, path: "/b.txt", filename: "b.txt", reason: "denied"), connectionID: connection)
        store.clear(path: "/a.txt", connectionID: connection)
        XCTAssertEqual(store.failures(connectionID: connection).map(\.kind), [.conflict, .create])
        store.clear(path: "/b.txt", connectionID: connection)
        XCTAssertEqual(store.failures(connectionID: connection).map(\.kind), [.conflict])
    }
}
