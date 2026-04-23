import XCTest
@testable import MoorCore

final class PluginEnabledStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "moor.plugin.enabled.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testReturnsDefaultWhenNoValueStored() {
        let store = PluginEnabledStore(defaults: defaults)
        XCTAssertTrue(store.isEnabled(pluginID: "p", default: true))
        XCTAssertFalse(store.isEnabled(pluginID: "p", default: false))
    }

    func testSetEnabledOverridesDefault() {
        let store = PluginEnabledStore(defaults: defaults)
        store.setEnabled(false, pluginID: "p")
        XCTAssertFalse(store.isEnabled(pluginID: "p", default: true))
        store.setEnabled(true, pluginID: "p")
        XCTAssertTrue(store.isEnabled(pluginID: "p", default: false))
    }

    func testClearRestoresDefault() {
        let store = PluginEnabledStore(defaults: defaults)
        store.setEnabled(false, pluginID: "p")
        store.clear(pluginID: "p")
        XCTAssertTrue(store.isEnabled(pluginID: "p", default: true))
    }

    func testDifferentPluginsAreIndependent() {
        let store = PluginEnabledStore(defaults: defaults)
        store.setEnabled(true, pluginID: "a")
        store.setEnabled(false, pluginID: "b")
        XCTAssertTrue(store.isEnabled(pluginID: "a", default: false))
        XCTAssertFalse(store.isEnabled(pluginID: "b", default: true))
    }
}
