import XCTest
import ZIPFoundation
@testable import MoorMinecraft

final class ClientModDetectorTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("detector-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeJar(filename: String, entries: [(path: String, body: Data)] = []) throws -> URL {
        let url = tempDir.appendingPathComponent(filename)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, body) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(body.count)) { pos, size in
                let start = Int(pos); let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return url
    }

    private func emptyDB() -> ClientOnlyModsDatabase {
        ClientOnlyModsDatabase(entries: [])
    }

    private func dbFlagging(sha1: String? = nil, prefix: String? = nil) -> ClientOnlyModsDatabase {
        let entry = ClientOnlyModEntry(
            projectID: "TEST",
            slug: "test",
            title: "Test",
            knownSHA1Hashes: sha1.map { [$0] } ?? [],
            filenamePrefixes: prefix.map { [$0] } ?? [],
            lastUpdated: Date()
        )
        return ClientOnlyModsDatabase(entries: [entry])
    }

    // MARK: - Strategy priority

    func testSHA1DatabaseMatchBeatsFabricMetadata() async throws {
        // A jar that declares `environment: "server"` but whose SHA-1 is in
        // the DB should still be flagged client-only via the DB — Strategy 1
        // has higher priority than Strategy 2.
        let manifest = """
        { "schemaVersion": 1, "id": "x", "environment": "server" }
        """
        let jar = try makeJar(filename: "some.jar", entries: [("fabric.mod.json", Data(manifest.utf8))])
        let sha1 = try HashVerifier.sha1Hex(of: jar)
        let detector = ClientModDetector(
            database: dbFlagging(sha1: sha1),
            modrinthClient: nil
        )
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .clientOnly)
        if case .bundledDatabase(_, let matchKey) = result.source {
            XCTAssertEqual(matchKey, .sha1)
        } else {
            XCTFail("Expected bundled DB SHA-1 source")
        }
    }

    func testFabricMetadataFlagsClient() async throws {
        let manifest = """
        { "schemaVersion": 1, "id": "x", "environment": "client" }
        """
        let jar = try makeJar(filename: "x.jar", entries: [("fabric.mod.json", Data(manifest.utf8))])
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: nil)
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .clientOnly)
        if case .fabricMetadata(let env) = result.source {
            XCTAssertEqual(env, "client")
        } else {
            XCTFail("Expected fabric source")
        }
    }

    func testFabricMetadataFlagsServerSafe() async throws {
        let manifest = """
        { "schemaVersion": 1, "environment": "*" }
        """
        let jar = try makeJar(filename: "x.jar", entries: [("fabric.mod.json", Data(manifest.utf8))])
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: nil)
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .serverSafe)
    }

    func testForgeMetadataFlagsClient() async throws {
        let toml = """
        [[mods]]
        modId = "m"
        side = "CLIENT"
        """
        let jar = try makeJar(filename: "m.jar", entries: [("META-INF/mods.toml", Data(toml.utf8))])
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: nil)
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .clientOnly)
        if case .forgeMetadata(let side) = result.source {
            XCTAssertEqual(side, "CLIENT")
        } else {
            XCTFail("Expected forge source")
        }
    }

    func testFilenamePrefixDBMatchWhenNoMetadata() async throws {
        let jar = try makeJar(filename: "sodium-fabric-0.5.8.jar")
        let detector = ClientModDetector(
            database: dbFlagging(prefix: "sodium-fabric"),
            modrinthClient: nil
        )
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .clientOnly)
        if case .bundledDatabase(_, let matchKey) = result.source {
            XCTAssertEqual(matchKey, .filenamePrefix)
        } else {
            XCTFail("Expected bundled DB filename-prefix source")
        }
    }

    func testUnknownFallbackWhenNothingMatches() async throws {
        let jar = try makeJar(filename: "uncategorized.jar")
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: nil)
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .unknown)
        if case .noSignal = result.source {} else { XCTFail("Expected noSignal") }
    }

    // MARK: - Network off path

    func testAllowNetworkFalseSkipsModrinth() async throws {
        // No local signal at all. With allowNetwork: false, detector should
        // return unknown without attempting any HTTP even if a client is
        // configured — verified implicitly by the detector not throwing
        // (a real ModrinthClient with a bogus URL would surface a failure).
        let jar = try makeJar(filename: "no-signals.jar")
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: ModrinthClient())
        let result = await detector.classify(jar: jar, allowNetwork: false)
        XCTAssertEqual(result.side, .unknown)
    }

    // MARK: - Confidence

    func testSHA1DatabaseMatchIsHighConfidence() {
        let entry = ClientOnlyModEntry(
            projectID: "x", slug: "x", title: "X",
            knownSHA1Hashes: ["abc"], filenamePrefixes: [], lastUpdated: Date()
        )
        let cls = ClientModClassification(side: .clientOnly, source: .bundledDatabase(entry: entry, matchedBy: .sha1))
        XCTAssertTrue(cls.isHighConfidence)
    }

    func testFilenameDatabaseMatchIsNotHighConfidence() {
        let entry = ClientOnlyModEntry(
            projectID: "x", slug: "x", title: "X",
            knownSHA1Hashes: [], filenamePrefixes: ["x"], lastUpdated: Date()
        )
        let cls = ClientModClassification(side: .clientOnly, source: .bundledDatabase(entry: entry, matchedBy: .filenamePrefix))
        XCTAssertFalse(cls.isHighConfidence)
    }

    func testFabricMetadataIsNotHighConfidence() {
        let cls = ClientModClassification(side: .clientOnly, source: .fabricMetadata(environment: "client"))
        XCTAssertFalse(cls.isHighConfidence)
    }

    // MARK: - classifyByDatabase (manifest-SHA path)

    func testClassifyByDatabaseHitsSha1() async throws {
        let detector = ClientModDetector(database: dbFlagging(sha1: "abc123"), modrinthClient: nil)
        let cls = detector.classifyByDatabase(sha1: "abc123", filename: "unrelated.jar")
        XCTAssertEqual(cls.side, .clientOnly)
    }

    func testClassifyByDatabaseFallsThroughToFilename() async throws {
        let detector = ClientModDetector(database: dbFlagging(prefix: "sodium"), modrinthClient: nil)
        let cls = detector.classifyByDatabase(sha1: "unknown", filename: "sodium-0.5.8.jar")
        XCTAssertEqual(cls.side, .clientOnly)
    }

    func testClassifyByDatabaseReturnsUnknownWhenNoMatch() async throws {
        let detector = ClientModDetector(database: emptyDB(), modrinthClient: nil)
        let cls = detector.classifyByDatabase(sha1: "x", filename: "y.jar")
        XCTAssertEqual(cls.side, .unknown)
    }
}
