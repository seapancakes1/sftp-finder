import XCTest
@testable import MoorCore

final class PluginStateStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "moor.plugin.state.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private struct Blob: Codable, Equatable {
        let kind: String
        let count: Int
    }

    func testRoundTripWriteRead() throws {
        let store = PluginStateStore(defaults: defaults)
        let blob = Blob(kind: "minecraft", count: 4)
        let connection = UUID()
        try store.write(blob, pluginID: "co.later.test", connectionID: connection)
        XCTAssertEqual(store.read(Blob.self, pluginID: "co.later.test", connectionID: connection), blob)
    }

    func testReadReturnsNilWhenMissing() {
        let store = PluginStateStore(defaults: defaults)
        XCTAssertNil(store.read(Blob.self, pluginID: "co.later.test", connectionID: UUID()))
    }

    func testReadReturnsNilWhenDecodeFails() throws {
        let store = PluginStateStore(defaults: defaults)
        // Write a different type that won't decode into Blob.
        struct Other: Codable { let foo: String }
        let connection = UUID()
        try store.write(Other(foo: "x"), pluginID: "co.later.test", connectionID: connection)
        XCTAssertNil(store.read(Blob.self, pluginID: "co.later.test", connectionID: connection))
    }

    func testClearRemovesOnlyTheTargetedEntry() throws {
        let store = PluginStateStore(defaults: defaults)
        let a = UUID()
        let b = UUID()
        try store.write(Blob(kind: "a", count: 1), pluginID: "p.1", connectionID: a)
        try store.write(Blob(kind: "b", count: 2), pluginID: "p.1", connectionID: b)
        store.clear(pluginID: "p.1", connectionID: a)
        XCTAssertNil(store.read(Blob.self, pluginID: "p.1", connectionID: a))
        XCTAssertNotNil(store.read(Blob.self, pluginID: "p.1", connectionID: b))
    }

    func testClearAllRemovesEveryPluginsEntryForConnection() throws {
        let store = PluginStateStore(defaults: defaults)
        let target = UUID()
        let other = UUID()
        try store.write(Blob(kind: "x", count: 1), pluginID: "p.1", connectionID: target)
        try store.write(Blob(kind: "y", count: 2), pluginID: "p.2", connectionID: target)
        try store.write(Blob(kind: "z", count: 3), pluginID: "p.1", connectionID: other)
        store.clearAll(connectionID: target)
        XCTAssertNil(store.read(Blob.self, pluginID: "p.1", connectionID: target))
        XCTAssertNil(store.read(Blob.self, pluginID: "p.2", connectionID: target))
        XCTAssertNotNil(store.read(Blob.self, pluginID: "p.1", connectionID: other))
    }
}
