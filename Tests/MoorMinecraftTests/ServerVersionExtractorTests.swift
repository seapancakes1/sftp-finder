import XCTest
@testable import MoorMinecraft

final class ServerVersionExtractorTests: XCTestCase {
    func testExtractsForgeMCAndLoader() {
        let result = ServerVersionExtractor.extract(
            engine: .forge,
            filenames: ["forge-1.20.1-47.1.0.jar", "readme.md"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
        XCTAssertEqual(result.loaderVersion, "47.1.0")
    }

    func testExtractsNeoForgeMCAndLoader() {
        let result = ServerVersionExtractor.extract(
            engine: .neoforge,
            filenames: ["neoforge-1.21.1-21.1.33.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.21.1")
        XCTAssertEqual(result.loaderVersion, "21.1.33")
    }

    func testExtractsPaperMC() {
        let result = ServerVersionExtractor.extract(
            engine: .paper,
            filenames: ["paper-1.20.1-196.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
        XCTAssertNil(result.loaderVersion)
    }

    func testExtractsPaperMCWithoutBuild() {
        let result = ServerVersionExtractor.extract(
            engine: .paper,
            filenames: ["paper-1.20.1.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
        XCTAssertNil(result.loaderVersion)
    }

    func testExtractsSpigotMC() {
        let result = ServerVersionExtractor.extract(
            engine: .spigot,
            filenames: ["spigot-1.20.1.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
        XCTAssertNil(result.loaderVersion)
    }

    func testExtractsVanillaWithDotSeparator() {
        let result = ServerVersionExtractor.extract(
            engine: .vanilla,
            filenames: ["minecraft_server.1.20.1.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
    }

    func testExtractsVanillaWithDashSeparator() {
        let result = ServerVersionExtractor.extract(
            engine: .vanilla,
            filenames: ["minecraft_server-1.20.1.jar"]
        )
        XCTAssertEqual(result.minecraftVersion, "1.20.1")
    }

    func testFabricReturnsNothing() {
        // fabric-server-launch.jar has no version info in its filename,
        // and we deliberately don't guess from other patterns.
        let result = ServerVersionExtractor.extract(
            engine: .fabric,
            filenames: ["fabric-server-launch.jar", "forge-1.20.1-47.1.0.jar"]
        )
        XCTAssertNil(result.minecraftVersion)
        XCTAssertNil(result.loaderVersion)
    }

    func testEngineNoneReturnsNothing() {
        let result = ServerVersionExtractor.extract(
            engine: nil,
            filenames: ["forge-1.20.1-47.1.0.jar"]
        )
        XCTAssertNil(result.minecraftVersion)
    }

    func testIgnoresModJarsEvenWithNumericSegments() {
        // Mod jars like "twilightforest-1.20-7.4.2.jar" have numeric
        // segments too, but we only scan for the engine's own pattern.
        // Twilightforest is a Forge *mod*, not a server jar, and it's a
        // foo-mc-ver pattern that LOOKS like forge but wouldn't match
        // because of the prefix.
        let result = ServerVersionExtractor.extract(
            engine: .forge,
            filenames: ["twilightforest-1.20-7.4.2.jar", "readme.md"]
        )
        XCTAssertNil(result.minecraftVersion)
    }

    func testMissingMCSegmentStaysNil() {
        let result = ServerVersionExtractor.extract(
            engine: .paper,
            filenames: ["paper.jar"]
        )
        XCTAssertNil(result.minecraftVersion)
    }

    func testFindsFirstMatchInList() {
        // Real server directories often contain multiple jars; the first
        // matching filename wins.
        let result = ServerVersionExtractor.extract(
            engine: .forge,
            filenames: [
                "README.md",
                "forge-1.19.2-43.3.0.jar",
                "forge-1.20.1-47.1.0.jar",   // ignored — first match already consumed
            ]
        )
        XCTAssertEqual(result.minecraftVersion, "1.19.2")
        XCTAssertEqual(result.loaderVersion, "43.3.0")
    }
}
