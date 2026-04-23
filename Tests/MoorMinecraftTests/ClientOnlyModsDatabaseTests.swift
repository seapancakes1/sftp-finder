import XCTest
@testable import MoorMinecraft

final class ClientOnlyModsDatabaseTests: XCTestCase {
    private func sample(
        projectID: String = "AAA",
        slug: String = "sodium",
        title: String = "Sodium",
        sha1: [String] = [],
        prefixes: [String] = []
    ) -> ClientOnlyModEntry {
        ClientOnlyModEntry(
            projectID: projectID,
            slug: slug,
            title: title,
            knownSHA1Hashes: sha1,
            filenamePrefixes: prefixes,
            lastUpdated: Date()
        )
    }

    func testExactSHA1MatchReturnsEntry() {
        let db = ClientOnlyModsDatabase(entries: [
            sample(sha1: ["abc123", "def456"], prefixes: ["sodium-fabric"])
        ])
        XCTAssertNotNil(db.match(sha1: "abc123"))
        XCTAssertNotNil(db.match(sha1: "DEF456"))     // case-insensitive
        XCTAssertNil(db.match(sha1: "nothere"))
    }

    func testFilenamePrefixMatch() {
        let db = ClientOnlyModsDatabase(entries: [
            sample(prefixes: ["sodium-fabric", "sodium"])
        ])
        XCTAssertNotNil(db.match(filename: "sodium-fabric-0.5.8.jar"))
        XCTAssertNotNil(db.match(filename: "sodium-0.5.8.jar"))
        XCTAssertNil(db.match(filename: "iris-1.7.0.jar"))
    }

    func testFilenamePrefixMatchIsCaseInsensitive() {
        let db = ClientOnlyModsDatabase(entries: [
            sample(prefixes: ["sodium-fabric"])
        ])
        XCTAssertNotNil(db.match(filename: "Sodium-Fabric-0.5.8.JAR"))
    }

    func testEmptyFilenamePrefixesAreIgnored() {
        let db = ClientOnlyModsDatabase(entries: [
            sample(prefixes: [""])  // should not create a wildcard match
        ])
        XCTAssertNil(db.match(filename: "anything.jar"))
    }

    func testLoadFromJSONRoundTrip() throws {
        let json = """
        {
          "version": 1,
          "entries": [
            {
              "projectID": "AAA",
              "slug": "sodium",
              "title": "Sodium",
              "knownSHA1Hashes": ["abc123"],
              "filenamePrefixes": ["sodium-fabric"],
              "lastUpdated": "2026-01-01T00:00:00Z"
            }
          ]
        }
        """
        let db = try ClientOnlyModsDatabase.load(data: Data(json.utf8))
        XCTAssertEqual(db.entryCount, 1)
        XCTAssertEqual(db.match(sha1: "abc123")?.title, "Sodium")
    }

    func testLoadMalformedJSONThrowsDecodeFailed() {
        XCTAssertThrowsError(
            try ClientOnlyModsDatabase.load(data: Data("not json".utf8))
        ) { err in
            XCTAssertEqual(err as? ClientOnlyModsDatabase.LoadError, .decodeFailed)
        }
    }

    func testBundledResourceLoadsSuccessfully() throws {
        // Sanity check: the committed JSON decodes even when empty.
        let db = try ClientOnlyModsDatabase.loadBundled()
        XCTAssertGreaterThanOrEqual(db.entryCount, 0)
    }
}
