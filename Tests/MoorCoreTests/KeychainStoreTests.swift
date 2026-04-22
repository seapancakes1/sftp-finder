import XCTest
@testable import MoorCore

final class KeychainStoreTests: XCTestCase {
    // Dedicated service namespace so tests never touch real credentials.
    private let testService = "co.later.Moor.tests.\(UUID().uuidString)"

    func makeStore() -> KeychainStore {
        // accessGroup is nil in tests — the xctest host isn't in the shared keychain group.
        KeychainStore(service: testService, accessGroup: nil)
    }

    func testSetAndReadRoundTrips() throws {
        let store = makeStore()
        let account = "alice@example.com"
        try store.set("hunter2", for: account)
        XCTAssertEqual(try store.string(for: account), "hunter2")
        try store.remove(account: account)
    }

    func testOverwriteReplacesValue() throws {
        let store = makeStore()
        let account = "bob"
        try store.set("first", for: account)
        try store.set("second", for: account)
        XCTAssertEqual(try store.string(for: account), "second")
        try store.remove(account: account)
    }

    func testMissingItemThrowsNotFound() {
        let store = makeStore()
        XCTAssertThrowsError(try store.string(for: "nobody")) { error in
            XCTAssertEqual(error as? KeychainError, .itemNotFound)
        }
    }

    func testRemoveOnMissingItemIsNoop() {
        let store = makeStore()
        XCTAssertNoThrow(try store.remove(account: "ghost"))
    }
}
