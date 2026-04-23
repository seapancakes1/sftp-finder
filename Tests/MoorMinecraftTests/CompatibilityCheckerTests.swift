import XCTest
@testable import MoorMinecraft

final class CompatibilityCheckerTests: XCTestCase {
    // MARK: - Minecraft version

    func testMCCompatibleOnExactMatch() {
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["1.20.1"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testMCCompatibleOnMajorMinorMatchDifferentPatch() {
        // Server 1.20.1 + mod declaring only 1.20 → compatible.
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["1.20"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testMCCompatibleWhenAnyOfModVersionsMatches() {
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["1.19.2", "1.20", "1.20.1", "1.20.2"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testMCMismatchWhenMajorMinorDiffers() {
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["1.19.2"]
        )
        guard case .mismatch = result else {
            return XCTFail("Expected mismatch, got \(result)")
        }
    }

    func testMCUnknownWhenServerVersionNil() {
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: nil,
            modVersions: ["1.20.1"]
        )
        XCTAssertEqual(result, .unknown)
    }

    func testMCUnknownWhenModVersionsEmpty() {
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: []
        )
        XCTAssertEqual(result, .unknown)
    }

    func testMCUnknownWhenAllModVersionsUnparseable() {
        // Snapshot versions like "23w07a" or pre-releases shouldn't cause a
        // false mismatch — we return unknown and show no pill.
        let result = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["23w07a", "1.20-pre1"]
        )
        // "1.20-pre1" is parseable as "1.20" under our regex (matches up
        // to the dash), so this should compare 1.20 == 1.20.1's major.minor
        // → compatible. Replace test with pure snapshots to ensure
        // unknown.
        XCTAssertEqual(result, .compatible)

        let snapshotsOnly = CompatibilityChecker.checkMinecraft(
            serverVersion: "1.20.1",
            modVersions: ["23w07a", "23w13a"]
        )
        XCTAssertEqual(snapshotsOnly, .unknown)
    }

    func testMajorMinorExtraction() {
        XCTAssertEqual(CompatibilityChecker.majorMinor(of: "1.20.1"), "1.20")
        XCTAssertEqual(CompatibilityChecker.majorMinor(of: "1.20"), "1.20")
        XCTAssertEqual(CompatibilityChecker.majorMinor(of: "1.20-pre1"), "1.20")
        XCTAssertEqual(CompatibilityChecker.majorMinor(of: "1.20.0-rc1"), "1.20")
        XCTAssertNil(CompatibilityChecker.majorMinor(of: "23w07a"))
        XCTAssertNil(CompatibilityChecker.majorMinor(of: "not a version"))
        XCTAssertNil(CompatibilityChecker.majorMinor(of: ""))
    }

    // MARK: - Loader

    func testLoaderCompatibleOnCanonicalMatch() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .fabric,
            modLoaders: ["fabric"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testLoaderCompatibleCaseInsensitive() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .forge,
            modLoaders: ["FORGE", "FaBrIc"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testLoaderMismatchFabricOnForge() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .forge,
            modLoaders: ["fabric"]
        )
        guard case .mismatch = result else {
            return XCTFail("Expected mismatch")
        }
    }

    func testLoaderQuiltOnFabricIsCompatible() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .fabric,
            modLoaders: ["quilt"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testLoaderFabricOnQuiltIsCompatible() {
        // Symmetric treatment — Quilt accepts Fabric mods.
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .fabric,   // Engine doesn't have a .quilt case today
            modLoaders: ["fabric", "quilt"]
        )
        XCTAssertEqual(result, .compatible)
    }

    func testLoaderUnknownWhenServerEngineNil() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: nil,
            modLoaders: ["fabric"]
        )
        XCTAssertEqual(result, .unknown)
    }

    func testLoaderUnknownWhenModLoadersEmpty() {
        let result = CompatibilityChecker.checkLoader(
            serverLoader: .fabric,
            modLoaders: []
        )
        XCTAssertEqual(result, .unknown)
    }

    func testLoaderUnknownOnNonModEngines() {
        // Paper/Spigot/Vanilla aren't mod loaders — can't compare against
        // a mod's `loaders` list. Return unknown rather than mismatch.
        XCTAssertEqual(
            CompatibilityChecker.checkLoader(serverLoader: .paper, modLoaders: ["fabric"]),
            .unknown
        )
        XCTAssertEqual(
            CompatibilityChecker.checkLoader(serverLoader: .spigot, modLoaders: ["forge"]),
            .unknown
        )
        XCTAssertEqual(
            CompatibilityChecker.checkLoader(serverLoader: .vanilla, modLoaders: ["neoforge"]),
            .unknown
        )
    }

    func testLoaderCanonicalize() {
        XCTAssertEqual(CompatibilityChecker.canonicalize(.fabric), "fabric")
        XCTAssertEqual(CompatibilityChecker.canonicalize(.forge), "forge")
        XCTAssertEqual(CompatibilityChecker.canonicalize(.neoforge), "neoforge")
        XCTAssertNil(CompatibilityChecker.canonicalize(.paper))
        XCTAssertNil(CompatibilityChecker.canonicalize(.spigot))
        XCTAssertNil(CompatibilityChecker.canonicalize(.vanilla))
    }
}
