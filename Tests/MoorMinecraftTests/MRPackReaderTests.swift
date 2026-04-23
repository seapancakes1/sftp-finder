import XCTest
import ZIPFoundation
@testable import MoorMinecraft

final class MRPackReaderTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mrpack-reader-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    /// Builds a synthetic .mrpack zip containing the supplied entries so tests
    /// can exercise the reader without shipping fixture binaries.
    private func makeMRPack(entries: [(path: String, body: Data)]) throws -> URL {
        let url = tempDir.appendingPathComponent("\(UUID().uuidString).mrpack")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, body) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(body.count)
            ) { position, size in
                let start = Int(position)
                let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return url
    }

    private let validIndexJSON = """
    {
      "formatVersion": 1,
      "game": "minecraft",
      "versionId": "1.0.0",
      "name": "Test Pack",
      "files": [],
      "dependencies": { "minecraft": "1.20.1", "fabric-loader": "0.15.0" }
    }
    """

    func testReadsIndexFromWellFormedMRPack() throws {
        let url = try makeMRPack(entries: [
            ("modrinth.index.json", Data(validIndexJSON.utf8))
        ])
        let index = try MRPackReader().readIndex(from: url)
        XCTAssertEqual(index.name, "Test Pack")
    }

    func testRaisesIndexMissingWhenNoManifest() throws {
        let url = try makeMRPack(entries: [
            ("overrides/foo.txt", Data("hi".utf8))
        ])
        XCTAssertThrowsError(try MRPackReader().readIndex(from: url)) { err in
            XCTAssertEqual(err as? MRPackError, .indexMissing)
        }
    }

    func testListsOverridesAndServerOverridesButNotClient() throws {
        let url = try makeMRPack(entries: [
            ("modrinth.index.json", Data(validIndexJSON.utf8)),
            ("overrides/config/a.json", Data("a".utf8)),
            ("server-overrides/config/a.json", Data("server-a".utf8)),
            ("client-overrides/options.txt", Data("client".utf8))
        ])
        let overrides = try MRPackReader().listOverrides(from: url)
        let kinds = Set(overrides.map { $0.kind })
        XCTAssertTrue(kinds.contains(.overrides))
        XCTAssertTrue(kinds.contains(.serverOverrides))
        let relativePaths = overrides.map { $0.relativePath }
        XCTAssertFalse(relativePaths.contains("options.txt"))
    }

    func testExtractsOverrideToDestination() throws {
        let payload = Data("payload-bytes".utf8)
        let url = try makeMRPack(entries: [
            ("modrinth.index.json", Data(validIndexJSON.utf8)),
            ("overrides/config/foo.json", payload)
        ])
        let reader = MRPackReader()
        let overrides = try reader.listOverrides(from: url)
        let first = try XCTUnwrap(overrides.first)
        let dest = tempDir.appendingPathComponent("extracted-\(UUID().uuidString)")
        try reader.extract(first, from: url, to: dest)
        let extracted = try Data(contentsOf: dest)
        XCTAssertEqual(extracted, payload)
    }

    func testThrowsOnUnsafeOverridePath() throws {
        let url = try makeMRPack(entries: [
            ("modrinth.index.json", Data(validIndexJSON.utf8)),
            ("overrides/../escape.txt", Data("".utf8))
        ])
        XCTAssertThrowsError(try MRPackReader().listOverrides(from: url))
    }
}
