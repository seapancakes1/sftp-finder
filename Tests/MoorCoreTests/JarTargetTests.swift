import XCTest
@testable import MoorCore

final class JarTargetTests: XCTestCase {
    func test_folderNames() {
        XCTAssertEqual(JarTarget.mods.folderName, "mods")
        XCTAssertEqual(JarTarget.plugins.folderName, "plugins")
    }

    func test_backupPrefixesAreDistinct() {
        // Distinct prefixes are load-bearing: BackupRotation matches by
        // prefix; a collision would cross-prune scan-mods and scan-plugins
        // histories.
        XCTAssertNotEqual(
            JarTarget.mods.backupKindPrefix,
            JarTarget.plugins.backupKindPrefix
        )
    }

    func test_backupSuffixMatchesPrefix() {
        // `kind` suffix feeds `moor-<kind>-<ISO>`; the resulting folder
        // name should start with the corresponding prefix.
        let modSub = "moor-\(JarTarget.mods.backupKindSuffix)-"
        let pluginSub = "moor-\(JarTarget.plugins.backupKindSuffix)-"
        XCTAssertEqual(modSub, JarTarget.mods.backupKindPrefix)
        XCTAssertEqual(pluginSub, JarTarget.plugins.backupKindPrefix)
    }

    func test_nounPluralization() {
        XCTAssertEqual(JarTarget.mods.nounFor(count: 1), "mod")
        XCTAssertEqual(JarTarget.mods.nounFor(count: 2), "mods")
        XCTAssertEqual(JarTarget.plugins.nounFor(count: 1), "plugin")
        XCTAssertEqual(JarTarget.plugins.nounFor(count: 0), "plugins")
    }

    func test_rawValuesMatchEnumNames() {
        // Raw values are user-visible in a few places (logs, possibly
        // persisted state). Lock them in.
        XCTAssertEqual(JarTarget.mods.rawValue, "mods")
        XCTAssertEqual(JarTarget.plugins.rawValue, "plugins")
    }
}
