import XCTest
@testable import MoorMinecraft
@testable import MoorCore

final class MoorMinecraftPluginTests: XCTestCase {
    func testPluginIdentity() {
        let plugin = MoorMinecraftPlugin()
        XCTAssertEqual(plugin.id, "co.later.moor.minecraft")
        XCTAssertEqual(plugin.displayName, "Minecraft")
        XCTAssertEqual(plugin.iconSystemName, "cube.fill")
        XCTAssertTrue(plugin.defaultEnabled)
    }
}
