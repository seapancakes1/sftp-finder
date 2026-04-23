import XCTest
@testable import MoorMinecraft

final class ModFilenameMatcherTests: XCTestCase {
    func testParsesSimpleVersionedName() {
        let parsed = ModFilenameMatcher.parse("sodium-fabric-0.5.8.jar")
        XCTAssertEqual(parsed.prefix, "sodium-fabric")
        XCTAssertEqual(parsed.version, "0.5.8")
    }

    func testParsesPlusMetadataInVersion() {
        let parsed = ModFilenameMatcher.parse("iris-1.7.0+mc1.20.1.jar")
        XCTAssertEqual(parsed.prefix, "iris")
        XCTAssertEqual(parsed.version, "1.7.0+mc1.20.1")
    }

    func testKeepsHyphenatedMCTagInPrefix() {
        // "appleskin-fabric-mc1.20-3.0.0.jar": the last `-<digit>` is the
        // "-3.0.0" part; "mc1.20" is part of the prefix.
        let parsed = ModFilenameMatcher.parse("appleskin-fabric-mc1.20-3.0.0.jar")
        XCTAssertEqual(parsed.prefix, "appleskin-fabric-mc1.20")
        XCTAssertEqual(parsed.version, "3.0.0")
    }

    func testHandlesMissingVersionSegment() {
        let parsed = ModFilenameMatcher.parse("unversioned-mod.jar")
        XCTAssertEqual(parsed.prefix, "unversioned-mod")
        XCTAssertEqual(parsed.version, "")
    }

    func testStripsJarExtensionCaseInsensitively() {
        let parsed = ModFilenameMatcher.parse("Sodium-0.5.8.JAR")
        XCTAssertEqual(parsed.prefix, "Sodium")
        XCTAssertEqual(parsed.version, "0.5.8")
    }

    func testAreSameModForVersionedUpgrade() {
        XCTAssertTrue(ModFilenameMatcher.areSameMod(
            "sodium-fabric-0.5.7.jar",
            "sodium-fabric-0.5.8.jar"
        ))
    }

    func testAreSameModIgnoresCaseInPrefix() {
        XCTAssertTrue(ModFilenameMatcher.areSameMod(
            "Sodium-Fabric-0.5.7.jar",
            "sodium-fabric-0.5.8.jar"
        ))
    }

    func testAreNotSameModForDifferentPrefix() {
        XCTAssertFalse(ModFilenameMatcher.areSameMod(
            "sodium-fabric-0.5.8.jar",
            "iris-1.7.0.jar"
        ))
    }

    func testAreSameModHandlesEmptyVersion() {
        // Two unversioned jars with the same stem match.
        XCTAssertTrue(ModFilenameMatcher.areSameMod("some-mod.jar", "some-mod.jar"))
        XCTAssertFalse(ModFilenameMatcher.areSameMod("some-mod.jar", "other-mod.jar"))
    }
}
