import XCTest
@testable import MoorMinecraft

final class EngineClassifierTests: XCTestCase {
    func testReturnsNilWhenNoEvidence() {
        XCTAssertNil(EngineClassifier.classify(names: ["README.md", "junk.txt"], directoryNames: []))
    }

    func testDetectsNeoForge() {
        let result = EngineClassifier.classify(
            names: ["neoforge-1.20.1-47.1.0.jar", "server.properties"],
            directoryNames: []
        )
        XCTAssertEqual(result, .neoforge)
    }

    func testNeoForgeWinsOverForge() {
        // A folder that contains both neoforge-*.jar AND a historical forge
        // artifact should classify as NeoForge — the ordering in the
        // classifier matters because "neoforge-" contains "forge-".
        let result = EngineClassifier.classify(
            names: ["neoforge-1.21.1.jar", "forge-1.16.5-36.0.0.jar"],
            directoryNames: []
        )
        XCTAssertEqual(result, .neoforge)
    }

    func testDetectsForge() {
        let result = EngineClassifier.classify(
            names: ["forge-1.20.1-47.1.0.jar", "eula.txt"],
            directoryNames: []
        )
        XCTAssertEqual(result, .forge)
    }

    func testDetectsFabricViaLauncherJar() {
        let result = EngineClassifier.classify(
            names: ["fabric-server-launch.jar", "server.properties"],
            directoryNames: []
        )
        XCTAssertEqual(result, .fabric)
    }

    func testDetectsFabricViaHiddenDirectory() {
        let result = EngineClassifier.classify(
            names: ["server.properties"],
            directoryNames: [".fabric"]
        )
        XCTAssertEqual(result, .fabric)
    }

    func testDetectsPaper() {
        let result = EngineClassifier.classify(
            names: ["paper-1.20.1-196.jar", "server.properties"],
            directoryNames: []
        )
        XCTAssertEqual(result, .paper)
    }

    func testDetectsSpigot() {
        let result = EngineClassifier.classify(
            names: ["spigot-1.20.1.jar", "eula.txt"],
            directoryNames: []
        )
        XCTAssertEqual(result, .spigot)
    }

    func testDetectsVanilla() {
        let result = EngineClassifier.classify(
            names: ["minecraft_server.1.20.1.jar", "eula.txt"],
            directoryNames: []
        )
        XCTAssertEqual(result, .vanilla)
    }

    func testCaseInsensitiveMatching() {
        let result = EngineClassifier.classify(
            names: ["Forge-1.20.1-47.1.0.jar"],
            directoryNames: []
        )
        XCTAssertEqual(result, .forge)
    }
}
