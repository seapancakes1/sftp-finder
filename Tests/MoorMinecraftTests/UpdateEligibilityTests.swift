import XCTest
@testable import MoorMinecraft

final class UpdateEligibilityTests: XCTestCase {

    // MARK: - MC version matching

    func test_exactMCMatchIsEligible() {
        XCTAssertTrue(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    func test_majorMinorMismatchIsNotEligible() {
        // Mod declares 1.20 (no patch). Server runs 1.20.1. Under the
        // old fuzzy rule this passed; strict match rejects it.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    func test_modSupportsMultipleMCVersionsIncludingServer() {
        // `game_versions` often lists every patch a release supports —
        // the rule is "contains", not "only target".
        XCTAssertTrue(UpdateEligibility.isEligible(
            gameVersions: ["1.20", "1.20.1", "1.20.2"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    func test_snapshotsDontCollide() {
        // Snapshot versions like "23w07a" are present on some mods but
        // rarely match a release server. Confirm they don't get matched
        // as releases.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["23w07a"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    // MARK: - Loader matching

    func test_loaderMustMatchExactly() {
        // Server runs Forge; a Fabric-only mod is not an eligible
        // update even if the MC version matches.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .forge
        ))
    }

    func test_quiltFabricCrossoverIsNotEligible() {
        // CompatibilityChecker allows Quilt↔Fabric for info pills. Update
        // suggestions do NOT — replacing a Fabric jar with a Quilt one
        // could surprise the user.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["quilt"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    func test_neoforgeMatchesNeoforge() {
        XCTAssertTrue(UpdateEligibility.isEligible(
            gameVersions: ["1.21.1"],
            loaders: ["neoforge"],
            serverMinecraftVersion: "1.21.1",
            serverEngine: .neoforge
        ))
    }

    func test_caseInsensitiveLoaderMatch() {
        // Some mod authors write `Fabric`, `FORGE`, etc.
        XCTAssertTrue(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["FABRIC"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .fabric
        ))
    }

    // MARK: - Missing server info

    func test_nilMCVersionReturnsFalse() {
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: nil,
            serverEngine: .fabric
        ))
    }

    func test_emptyMCVersionReturnsFalse() {
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: "",
            serverEngine: .fabric
        ))
    }

    func test_nilEngineReturnsFalse() {
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: nil
        ))
    }

    // MARK: - Non-mod engines

    func test_paperServerNeverGetsSuggestions() {
        // Paper runs Bukkit plugins, not Modrinth mods. Never suggest
        // updates — the Modrinth `loaders` array doesn't have a Paper
        // counterpart for the mod-side API.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["paper"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .paper
        ))
    }

    func test_vanillaServerNeverGetsSuggestions() {
        // Vanilla has no mods. Always false.
        XCTAssertFalse(UpdateEligibility.isEligible(
            gameVersions: ["1.20.1"],
            loaders: ["fabric"],
            serverMinecraftVersion: "1.20.1",
            serverEngine: .vanilla
        ))
    }

    // MARK: - Canonical loader name mapping

    func test_canonicalLoaderName() {
        XCTAssertEqual(UpdateEligibility.canonicalLoaderName(for: .fabric), "fabric")
        XCTAssertEqual(UpdateEligibility.canonicalLoaderName(for: .forge), "forge")
        XCTAssertEqual(UpdateEligibility.canonicalLoaderName(for: .neoforge), "neoforge")
        XCTAssertNil(UpdateEligibility.canonicalLoaderName(for: .paper))
        XCTAssertNil(UpdateEligibility.canonicalLoaderName(for: .spigot))
        XCTAssertNil(UpdateEligibility.canonicalLoaderName(for: .vanilla))
    }
}
