import XCTest
@testable import MoorMinecraft

final class ModrinthIndexTests: XCTestCase {
    private func decode(_ json: String) throws -> ModrinthIndex {
        let data = Data(json.utf8)
        return try JSONDecoder().decode(ModrinthIndex.self, from: data)
    }

    private let validMinimal = """
    {
      "formatVersion": 1,
      "game": "minecraft",
      "versionId": "1.0.0",
      "name": "Test Pack",
      "files": [],
      "dependencies": { "minecraft": "1.20.1", "fabric-loader": "0.15.0" }
    }
    """

    func testDecodesMinimalPack() throws {
        let index = try decode(validMinimal)
        XCTAssertEqual(index.name, "Test Pack")
        XCTAssertEqual(index.minecraftVersion, "1.20.1")
        XCTAssertEqual(index.loader, .fabric)
        XCTAssertEqual(index.loaderVersion, "0.15.0")
        XCTAssertTrue(index.files.isEmpty)
    }

    func testRejectsUnsupportedFormatVersion() {
        let json = """
        { "formatVersion": 2, "game": "minecraft", "versionId": "v", "name": "n", "files": [], "dependencies": {} }
        """
        XCTAssertThrowsError(try decode(json)) { err in
            XCTAssertEqual(err as? MRPackError, .unsupportedFormatVersion(2))
        }
    }

    func testRejectsUnsupportedGame() {
        let json = """
        { "formatVersion": 1, "game": "factorio", "versionId": "v", "name": "n", "files": [], "dependencies": {} }
        """
        XCTAssertThrowsError(try decode(json)) { err in
            XCTAssertEqual(err as? MRPackError, .unsupportedGame("factorio"))
        }
    }

    func testRejectsUnsafeFilePath() {
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "n",
          "files": [
            {
              "path": "../escape.jar",
              "hashes": { "sha1": "aa", "sha512": "bb" },
              "downloads": ["https://example.com/e.jar"],
              "fileSize": 1
            }
          ],
          "dependencies": {}
        }
        """
        XCTAssertThrowsError(try decode(json)) { err in
            if case .unsafePath = err as? MRPackError {} else {
                XCTFail("Expected unsafePath, got \(err)")
            }
        }
    }

    func testShouldInstallOnServerDefaultsTrue() {
        let entry = ModrinthIndex.FileEntry(
            path: "mods/a.jar",
            hashes: .init(sha1: "a", sha512: "b"),
            env: nil,
            downloads: [URL(string: "https://e.com/a.jar")!],
            fileSize: 10
        )
        XCTAssertTrue(entry.shouldInstallOnServer)
    }

    func testShouldInstallOnServerRespectsUnsupported() {
        let entry = ModrinthIndex.FileEntry(
            path: "mods/a.jar",
            hashes: .init(sha1: "a", sha512: "b"),
            env: .init(client: .required, server: .unsupported),
            downloads: [URL(string: "https://e.com/a.jar")!],
            fileSize: 10
        )
        XCTAssertFalse(entry.shouldInstallOnServer)
    }

    func testShouldInstallOnServerTreatsOptionalAsInstall() {
        let entry = ModrinthIndex.FileEntry(
            path: "mods/a.jar",
            hashes: .init(sha1: "a", sha512: "b"),
            env: .init(client: .required, server: .optional),
            downloads: [URL(string: "https://e.com/a.jar")!],
            fileSize: 10
        )
        XCTAssertTrue(entry.shouldInstallOnServer)
    }

    func testLoaderPrecedenceNeoforgeOverForge() throws {
        let json = """
        { "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "n",
          "files": [], "dependencies": { "minecraft": "1.21.1", "forge": "50.0", "neoforge": "21.1" } }
        """
        let index = try decode(json)
        XCTAssertEqual(index.loader, .neoforge)
    }

    func testLoaderDetectsQuilt() throws {
        let json = """
        { "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "n",
          "files": [], "dependencies": { "minecraft": "1.20.1", "quilt-loader": "0.21.0" } }
        """
        let index = try decode(json)
        XCTAssertEqual(index.loader, .quilt)
    }
}
