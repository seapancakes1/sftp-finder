import XCTest
@testable import MoorMinecraft

final class ModsTomlScannerTests: XCTestCase {
    func testFindsModIdInsideModsTable() {
        let toml = """
        modLoader = "javafml"
        loaderVersion = "[47,)"

        [[mods]]
        modId = "examplemod"
        version = "1.0.0"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.modIds, ["examplemod"])
        XCTAssertNil(result.side)
    }

    func testPicksUpPerModSide() {
        let toml = """
        [[mods]]
        modId = "clientonly"
        side = "CLIENT"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.side, "CLIENT")
    }

    func testPicksUpTopLevelSideWhenModSideMissing() {
        let toml = """
        side = "BOTH"
        [[mods]]
        modId = "somemod"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.side, "BOTH")
    }

    func testModSideOverridesTopLevelSide() {
        let toml = """
        side = "BOTH"
        [[mods]]
        modId = "somemod"
        side = "SERVER"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.side, "SERVER")
    }

    func testSupportsMultipleModsEntries() {
        let toml = """
        [[mods]]
        modId = "a"
        [[mods]]
        modId = "b"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.modIds, ["a", "b"])
    }

    func testIgnoresCommentsAndBlankLines() {
        let toml = """
        # this is a comment

        [[mods]]
        modId = "clean"   # trailing comment
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.modIds, ["clean"])
    }

    func testLeavingModsTableViaSingleBracketHeader() {
        let toml = """
        [[mods]]
        modId = "firstmod"
        side = "CLIENT"

        [dependencies.firstmod]
        side = "BOTH"
        """
        // The `side` inside `[dependencies.firstmod]` should NOT overwrite
        // the per-mod side.
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.side, "CLIENT")
    }

    func testDisplayTestParsed() {
        let toml = """
        [[mods]]
        modId = "foo"
        displayTest = "MATCH_VERSION"
        """
        let result = ModsTomlScanner.scan(toml)
        XCTAssertEqual(result.displayTest, "MATCH_VERSION")
    }
}
