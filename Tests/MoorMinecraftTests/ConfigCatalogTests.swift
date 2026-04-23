import XCTest
@testable import MoorMinecraft

final class ConfigCatalogTests: XCTestCase {

    func test_bundledCatalogDecodes() {
        // Loading the bundled resource must not throw.
        let catalog = ConfigCatalog.shared
        XCTAssertNotNil(catalog.entry(forFilename: "server.properties", key: "difficulty"))
    }

    func test_knownServerPropertyLookup() {
        let catalog = ConfigCatalog.shared
        let entry = catalog.entry(forFilename: "server.properties", key: "difficulty")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.kind, .enumeration)
        XCTAssertEqual(entry?.enumValues, ["peaceful", "easy", "normal", "hard"])
    }

    func test_unknownKeyReturnsNil() {
        let catalog = ConfigCatalog.shared
        XCTAssertNil(catalog.entry(forFilename: "server.properties", key: "not-a-real-key"))
    }

    func test_serverPropertiesAlwaysRestartRequired() {
        // Even for a key that isn't in the catalog, editing
        // server.properties should surface a restart advisory.
        let catalog = ConfigCatalog.shared
        XCTAssertTrue(catalog.requiresRestart(
            filename: "server.properties",
            updatedKeys: ["made-up-key"]
        ))
    }

    func test_paperGlobalRequiresRestartOnlyForCatalogedKeys() {
        let catalog = ConfigCatalog.shared
        // `anti-xray.enabled` is cataloged + restartRequired: true.
        XCTAssertTrue(catalog.requiresRestart(
            filename: "paper-global.yml",
            updatedKeys: ["anti-xray.enabled"]
        ))
        // Unknown key: no catalog entry → no restart signal.
        XCTAssertFalse(catalog.requiresRestart(
            filename: "paper-global.yml",
            updatedKeys: ["made-up-key"]
        ))
    }

    func test_basenameMatchIgnoresPath() {
        // Full path → should still match by basename.
        let catalog = ConfigCatalog.shared
        XCTAssertNotNil(catalog.entry(
            forFilename: "/srv/mc/server.properties",
            key: "difficulty"
        ))
    }
}
