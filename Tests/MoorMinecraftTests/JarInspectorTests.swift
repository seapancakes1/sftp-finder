import XCTest
import ZIPFoundation
@testable import MoorMinecraft

final class JarInspectorTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jar-inspector-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeJar(filename: String, entries: [(path: String, body: Data)]) throws -> URL {
        let url = tempDir.appendingPathComponent(filename)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, body) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(body.count)
            ) { pos, size in
                let start = Int(pos); let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return url
    }

    // MARK: - Fabric

    func testFabricClientOnlyEnvironment() throws {
        let manifest = """
        { "schemaVersion": 1, "id": "sodium", "version": "0.5.8", "environment": "client" }
        """
        let jar = try makeJar(
            filename: "sodium-0.5.8.jar",
            entries: [("fabric.mod.json", Data(manifest.utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .fabric)
        XCTAssertEqual(metadata.fabricEnvironment, "client")
        XCTAssertEqual(metadata.fabricModIDs, ["sodium"])
    }

    func testFabricServerEnvironment() throws {
        let manifest = """
        { "schemaVersion": 1, "id": "serversidedmod", "version": "1.0", "environment": "server" }
        """
        let jar = try makeJar(
            filename: "serversidedmod.jar",
            entries: [("fabric.mod.json", Data(manifest.utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .fabric)
        XCTAssertEqual(metadata.fabricEnvironment, "server")
    }

    func testFabricBothEnvironmentWildcard() throws {
        let manifest = """
        { "schemaVersion": 1, "id": "universalmod", "environment": "*" }
        """
        let jar = try makeJar(
            filename: "universal.jar",
            entries: [("fabric.mod.json", Data(manifest.utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.fabricEnvironment, "*")
    }

    func testFabricMissingEnvironment() throws {
        let manifest = """
        { "schemaVersion": 1, "id": "noenv" }
        """
        let jar = try makeJar(
            filename: "noenv.jar",
            entries: [("fabric.mod.json", Data(manifest.utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .fabric)
        XCTAssertNil(metadata.fabricEnvironment)
    }

    func testForgeSide() throws {
        let toml = """
        modLoader = "javafml"
        [[mods]]
        modId = "examplemod"
        side = "CLIENT"
        """
        let jar = try makeJar(
            filename: "examplemod-1.jar",
            entries: [("META-INF/mods.toml", Data(toml.utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .forge)
        XCTAssertEqual(metadata.forgeSide, "CLIENT")
        XCTAssertEqual(metadata.forgeModIDs, ["examplemod"])
    }

    func testNeoForgeIdentifiedBeforeForge() throws {
        let toml = """
        [[mods]]
        modId = "neomod"
        side = "BOTH"
        """
        // Jar ships BOTH neoforge.mods.toml + mods.toml (common for compat).
        let jar = try makeJar(
            filename: "neomod-1.jar",
            entries: [
                ("META-INF/neoforge.mods.toml", Data(toml.utf8)),
                ("META-INF/mods.toml", Data("[[mods]]\nmodId = \"neomod\"".utf8))
            ]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .neoforge)
    }

    func testUnknownWhenNoManifestPresent() throws {
        let jar = try makeJar(
            filename: "mystery.jar",
            entries: [("README.txt", Data("hi".utf8))]
        )
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .unknown)
    }

    func testMalformedFabricJSONDoesNotThrow() throws {
        let jar = try makeJar(
            filename: "broken.jar",
            entries: [("fabric.mod.json", Data("{ not json }".utf8))]
        )
        // Inspector recognizes Fabric (manifest present) but swallows the
        // parse error — downstream detector treats missing env as "no signal"
        // rather than failing the whole scan.
        let metadata = try JarInspector().inspect(jar: jar)
        XCTAssertEqual(metadata.loader, .fabric)
        XCTAssertNil(metadata.fabricEnvironment)
    }
}
