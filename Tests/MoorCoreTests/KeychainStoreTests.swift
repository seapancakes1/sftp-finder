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

    // Regression: on macOS, `keychain-access-groups` only suppresses the
    // cross-process prompt in the data-protection keychain. If this flag
    // falls off the query, the File Provider extension will prompt for
    // the login keychain password on every credential read.
    func testAccessGroupQueryOptsIntoDataProtectionKeychain() {
        let store = KeychainStore(service: testService, accessGroup: "3VB6MP29FK.co.later.Moor.shared")
        let query = store.baseQuery(account: "anyone")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "3VB6MP29FK.co.later.Moor.shared")
    }

    func testNoAccessGroupStaysOnFileBasedKeychain() {
        let store = KeychainStore(service: testService, accessGroup: nil)
        let query = store.baseQuery(account: "anyone")
        XCTAssertNil(query[kSecUseDataProtectionKeychain as String])
        XCTAssertNil(query[kSecAttrAccessGroup as String])
    }
}
