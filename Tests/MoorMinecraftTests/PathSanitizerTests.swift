import XCTest
@testable import MoorMinecraft

final class PathSanitizerTests: XCTestCase {
    func testAcceptsSimpleRelativePath() throws {
        XCTAssertEqual(try PathSanitizer.sanitize("mods/sodium.jar"), "mods/sodium.jar")
    }

    func testAcceptsDeeplyNestedPath() throws {
        XCTAssertEqual(
            try PathSanitizer.sanitize("config/nested/deeply/value.json"),
            "config/nested/deeply/value.json"
        )
    }

    func testRejectsAbsolutePath() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("/etc/passwd"))
    }

    func testRejectsParentComponent() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("../outside.jar"))
        XCTAssertThrowsError(try PathSanitizer.sanitize("mods/../../outside.jar"))
        XCTAssertThrowsError(try PathSanitizer.sanitize("mods/.."))
    }

    func testAllowsComponentsStartingWithDotButNotDotDot() throws {
        // `.fabric/` is a legitimate Fabric hidden dir; `.foo` is fine.
        XCTAssertNoThrow(try PathSanitizer.sanitize(".fabric/foo"))
        XCTAssertNoThrow(try PathSanitizer.sanitize(".bashrc"))
    }

    func testRejectsBackslashes() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("mods\\sodium.jar"))
    }

    func testRejectsWindowsDrivePrefix() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("C:/mods"))
    }

    func testRejectsEmpty() {
        XCTAssertThrowsError(try PathSanitizer.sanitize(""))
    }

    func testRejectsEmptyComponents() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("mods//sodium.jar"))
    }

    func testRejectsNullByte() {
        XCTAssertThrowsError(try PathSanitizer.sanitize("mods/foo\0.jar"))
    }

    func testIsSafeMatchesSanitize() {
        XCTAssertTrue(PathSanitizer.isSafe("mods/foo.jar"))
        XCTAssertFalse(PathSanitizer.isSafe("../escape"))
    }
}
