import XCTest
@testable import MoorMinecraft
@testable import MoorCore

final class MoorMinecraftPluginTests: XCTestCase {
    func testPluginIdentity() {
        let plugin = MoorMinecraftPlugin(presets: [])
        XCTAssertEqual(plugin.id, "co.later.moor.minecraft")
        XCTAssertEqual(plugin.displayName, "Minecraft")
        XCTAssertEqual(plugin.iconSystemName, "cube.fill")
        XCTAssertTrue(plugin.defaultEnabled)
    }

    func testPresetsPassThroughWhenInjected() {
        let injected = [
            ConnectionPreset(
                id: "fake-host",
                providerID: MoorMinecraftPlugin.pluginID,
                category: "Minecraft Hosting",
                name: "FakeHost",
                defaultProtocol: .sftp,
                defaultPort: 2022,
                defaultRemotePath: "/",
                credentialHelpText: "test",
                credentialHelpURL: nil,
                iconSystemName: "server.rack",
                verified: true
            )
        ]
        let plugin = MoorMinecraftPlugin(presets: injected)
        XCTAssertEqual(plugin.presets(), injected)
    }

    func testBundledPresetsDecode() throws {
        // Boot the plugin with `nil` so it reads the real bundled JSON.
        // Should not throw even when the JSON is an empty array; any decode
        // failure is swallowed to an empty preset list so the plugin never
        // crashes the app on malformed resources.
        let plugin = MoorMinecraftPlugin()
        _ = plugin.presets()
    }

    func testBundledPresetsAllReferenceMinecraftCategory() {
        let plugin = MoorMinecraftPlugin()
        let presets = plugin.presets()
        XCTAssertFalse(presets.isEmpty)
        for preset in presets {
            XCTAssertEqual(preset.providerID, MoorMinecraftPlugin.pluginID)
            XCTAssertTrue(
                preset.category.localizedCaseInsensitiveContains("Minecraft"),
                "Expected Minecraft-category preset, got '\(preset.category)' for '\(preset.name)'"
            )
        }
    }

    func testBundledPresetsHaveHelpURLsWhereVerified() {
        // Verified entries should at minimum point at a doc URL — that's the
        // reason to ship a verified preset rather than a stub.
        let plugin = MoorMinecraftPlugin()
        for preset in plugin.presets() where preset.verified {
            XCTAssertNotNil(
                preset.credentialHelpURL,
                "Verified preset \(preset.id) is missing a credentialHelpURL"
            )
        }
    }
}
