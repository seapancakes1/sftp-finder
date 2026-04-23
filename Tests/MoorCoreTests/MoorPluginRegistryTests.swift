import XCTest
@testable import MoorCore

final class MoorPluginRegistryTests: XCTestCase {
    private func makeRegistry() -> MoorPluginRegistry {
        let suite = UserDefaults(suiteName: "moor.plugin.registry.tests.\(UUID().uuidString)")!
        return MoorPluginRegistry(enabledStore: PluginEnabledStore(defaults: suite))
    }

    func testRegistersAndRetrievesPlugin() {
        let registry = makeRegistry()
        let plugin = FakePlugin(id: "test.fake", defaultEnabled: true)
        registry.register(plugin)
        XCTAssertNotNil(registry.plugin(withID: "test.fake"))
        XCTAssertEqual(registry.allPlugins().count, 1)
    }

    func testRegisterIsIdempotentOnID() {
        let registry = makeRegistry()
        let first = FakePlugin(id: "test.fake", defaultEnabled: true, marker: 1)
        let second = FakePlugin(id: "test.fake", defaultEnabled: true, marker: 2)
        registry.register(first)
        registry.register(second)
        let fetched = registry.plugin(withID: "test.fake") as? FakePlugin
        XCTAssertEqual(fetched?.marker, 2)
        XCTAssertEqual(registry.allPlugins().count, 1)
    }

    func testPreservesRegistrationOrder() {
        let registry = makeRegistry()
        registry.register(FakePlugin(id: "b", defaultEnabled: true))
        registry.register(FakePlugin(id: "a", defaultEnabled: true))
        registry.register(FakePlugin(id: "c", defaultEnabled: true))
        XCTAssertEqual(registry.allPlugins().map(\.id), ["b", "a", "c"])
    }

    func testUnregisterRemovesPlugin() {
        let registry = makeRegistry()
        registry.register(FakePlugin(id: "x", defaultEnabled: true))
        registry.unregister(pluginID: "x")
        XCTAssertNil(registry.plugin(withID: "x"))
        XCTAssertTrue(registry.allPlugins().isEmpty)
    }

    func testEnabledDefaultsToPluginDefault() {
        let registry = makeRegistry()
        let on = FakePlugin(id: "on", defaultEnabled: true)
        let off = FakePlugin(id: "off", defaultEnabled: false)
        registry.register(on)
        registry.register(off)
        XCTAssertTrue(registry.isEnabled(on))
        XCTAssertFalse(registry.isEnabled(off))
    }

    func testSetEnabledOverridesDefault() {
        let registry = makeRegistry()
        let plugin = FakePlugin(id: "toggle", defaultEnabled: true)
        registry.register(plugin)
        registry.setEnabled(false, for: plugin)
        XCTAssertFalse(registry.isEnabled(plugin))
        registry.setEnabled(true, for: plugin)
        XCTAssertTrue(registry.isEnabled(plugin))
    }

    // MARK: - Helpers

    private struct FakePlugin: MoorPlugin {
        let id: String
        let displayName: String = "Fake"
        let iconSystemName: String = "circle"
        let defaultEnabled: Bool
        var marker: Int = 0
    }
}
