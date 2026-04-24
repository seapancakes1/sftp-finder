import XCTest
@testable import MoorCore
@testable import MoorMinecraft

final class ClientOnlyOverrideStoreTests: XCTestCase {

    private func makeStore() -> (ClientOnlyOverrideStore, PluginStateStore) {
        // Each test gets its own UserDefaults suite so state doesn't
        // bleed between cases.
        let suite = UserDefaults(suiteName: "moor.override.tests.\(UUID().uuidString)")!
        let plugin = PluginStateStore(defaults: suite)
        let store = ClientOnlyOverrideStore(stateStore: plugin)
        return (store, plugin)
    }

    func test_defaultsToNotOverridden() {
        let (store, _) = makeStore()
        XCTAssertFalse(store.isOverridden(sha1: "abc", connectionID: UUID()))
    }

    func test_setOverriddenTruePersistsAcrossReads() {
        let (store, _) = makeStore()
        let conn = UUID()
        store.setOverridden(true, sha1: "abc123", connectionID: conn)
        XCTAssertTrue(store.isOverridden(sha1: "abc123", connectionID: conn))
    }

    func test_setOverriddenFalseRemoves() {
        let (store, _) = makeStore()
        let conn = UUID()
        store.setOverridden(true, sha1: "abc", connectionID: conn)
        store.setOverridden(false, sha1: "abc", connectionID: conn)
        XCTAssertFalse(store.isOverridden(sha1: "abc", connectionID: conn))
    }

    func test_perConnectionScoping() {
        // Accepting a mod on one server doesn't bless it on another.
        let (store, _) = makeStore()
        let a = UUID()
        let b = UUID()
        store.setOverridden(true, sha1: "sodium-hash", connectionID: a)
        XCTAssertTrue(store.isOverridden(sha1: "sodium-hash", connectionID: a))
        XCTAssertFalse(store.isOverridden(sha1: "sodium-hash", connectionID: b))
    }

    func test_caseInsensitiveSHA1Match() {
        // SHA-1 hex strings sometimes land uppercased in various tools.
        // The store should normalize for read + write.
        let (store, _) = makeStore()
        let conn = UUID()
        store.setOverridden(true, sha1: "ABC123", connectionID: conn)
        XCTAssertTrue(store.isOverridden(sha1: "abc123", connectionID: conn))
        XCTAssertTrue(store.isOverridden(sha1: "ABc123", connectionID: conn))
    }

    func test_multipleOverridesOnSameConnection() {
        let (store, _) = makeStore()
        let conn = UUID()
        store.setOverridden(true, sha1: "a", connectionID: conn)
        store.setOverridden(true, sha1: "b", connectionID: conn)
        store.setOverridden(true, sha1: "c", connectionID: conn)
        XCTAssertTrue(store.isOverridden(sha1: "a", connectionID: conn))
        XCTAssertTrue(store.isOverridden(sha1: "b", connectionID: conn))
        XCTAssertTrue(store.isOverridden(sha1: "c", connectionID: conn))
        // Removing one leaves the others intact.
        store.setOverridden(false, sha1: "b", connectionID: conn)
        XCTAssertTrue(store.isOverridden(sha1: "a", connectionID: conn))
        XCTAssertFalse(store.isOverridden(sha1: "b", connectionID: conn))
        XCTAssertTrue(store.isOverridden(sha1: "c", connectionID: conn))
    }

    func test_clearAllRemovesEveryOverride() {
        let (store, _) = makeStore()
        let conn = UUID()
        store.setOverridden(true, sha1: "a", connectionID: conn)
        store.setOverridden(true, sha1: "b", connectionID: conn)
        store.clearAll(connectionID: conn)
        XCTAssertFalse(store.isOverridden(sha1: "a", connectionID: conn))
        XCTAssertFalse(store.isOverridden(sha1: "b", connectionID: conn))
    }

    func test_persistsViaStateStore() {
        // Write with one instance, read with a fresh instance backed by
        // the same PluginStateStore — confirm persistence.
        let (writer, plugin) = makeStore()
        let conn = UUID()
        writer.setOverridden(true, sha1: "persisted", connectionID: conn)
        let reader = ClientOnlyOverrideStore(stateStore: plugin)
        XCTAssertTrue(reader.isOverridden(sha1: "persisted", connectionID: conn))
    }
}
