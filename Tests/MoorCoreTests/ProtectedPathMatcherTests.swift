import XCTest
@testable import MoorCore

final class ProtectedPathMatcherTests: XCTestCase {
    private func makePath(_ path: String, typed: Bool = true) -> ProtectedPath {
        ProtectedPath(
            connectionID: UUID(),
            pluginID: "test",
            path: path,
            humanName: "Thing",
            reason: "test",
            requiresTypedConfirmation: typed
        )
    }

    func testExactMatch() {
        let world = makePath("/mc/world")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world]))
    }

    func testExactMatchIsCaseInsensitive() {
        let world = makePath("/mc/World")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world]))
    }

    func testDeletingAncestorOfProtectedPathMatches() {
        let world = makePath("/mc/world")
        // Deleting the parent "/mc" would take out "/mc/world" as a side effect,
        // so it matches.
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc", against: [world]))
    }

    func testDeletingDescendantOfProtectedPathDoesNotMatch() {
        let world = makePath("/mc/world")
        // Users legitimately prune files inside a protected folder. Don't block
        // deletes inside world/.
        XCTAssertNil(ProtectedPathMatcher.match(deletePath: "/mc/world/playerdata/foo.dat", against: [world]))
    }

    func testSiblingOfProtectedPathDoesNotMatch() {
        let world = makePath("/mc/world")
        XCTAssertNil(ProtectedPathMatcher.match(deletePath: "/mc/worldbackup", against: [world]))
        XCTAssertNil(ProtectedPathMatcher.match(deletePath: "/mc/world2", against: [world]))
    }

    func testTrailingSlashNormalizes() {
        let world = makePath("/mc/world/")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world]))
        let world2 = makePath("/mc/world")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world/", against: [world2]))
    }

    func testRepeatedSlashesNormalize() {
        let world = makePath("//mc///world")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world]))
    }

    func testMissingLeadingSlashNormalizes() {
        let world = makePath("mc/world")
        XCTAssertNotNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world]))
    }

    func testReturnsFirstMatchingProtectedPath() {
        let world = makePath("/mc/world", typed: true)
        let config = makePath("/mc/config", typed: false)
        let match = ProtectedPathMatcher.match(deletePath: "/mc/world", against: [world, config])
        XCTAssertEqual(match?.path, "/mc/world")
    }

    func testEmptyProtectedListDoesNotMatch() {
        XCTAssertNil(ProtectedPathMatcher.match(deletePath: "/mc/world", against: []))
    }
}
