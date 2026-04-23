import XCTest
import ZIPFoundation
@testable import MoorMinecraft

final class JarInspectorPluginKindTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jar-inspector-kind-tests-\(UUID().uuidString)")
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

    func test_pluginYmlOnly_returnsPlugin() throws {
        let jar = try makeJar(
            filename: "EssentialsX.jar",
            entries: [("plugin.yml", Data("name: EssentialsX\nversion: 2.20".utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .plugin)
    }

    func test_paperPluginYml_returnsPlugin() throws {
        let jar = try makeJar(
            filename: "PaperPlugin.jar",
            entries: [("paper-plugin.yml", Data("name: PaperPlugin".utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .plugin)
    }

    func test_fabricModJson_returnsMod() throws {
        let jar = try makeJar(
            filename: "sodium-0.5.8.jar",
            entries: [("fabric.mod.json", Data(#"{ "schemaVersion": 1, "id": "sodium" }"#.utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .mod)
    }

    func test_modsToml_returnsMod() throws {
        let jar = try makeJar(
            filename: "jei.jar",
            entries: [("META-INF/mods.toml", Data("[[mods]]\nmodId=\"jei\"".utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .mod)
    }

    func test_neoforgeModsToml_returnsMod() throws {
        let jar = try makeJar(
            filename: "neomod.jar",
            entries: [("META-INF/neoforge.mods.toml", Data("[[mods]]\nmodId=\"neo\"".utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .mod)
    }

    func test_bothManifests_returnsHybrid() throws {
        // Rare: a jar shipping both a plugin manifest and a mod manifest
        // (e.g. Sinytra-style compatibility shims).
        let jar = try makeJar(
            filename: "hybrid.jar",
            entries: [
                ("plugin.yml", Data("name: H".utf8)),
                ("fabric.mod.json", Data(#"{ "schemaVersion": 1 }"#.utf8)),
            ]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .hybrid)
    }

    func test_noManifests_returnsUnknown() throws {
        let jar = try makeJar(
            filename: "mystery.jar",
            entries: [("README.txt", Data("hello".utf8))]
        )
        XCTAssertEqual(JarInspector().inspectKind(jar: jar), .unknown)
    }

    func test_unreadableJar_returnsUnknown() {
        // Point at a non-existent path — archive open fails, we return
        // `.unknown` rather than throwing.
        let missing = tempDir.appendingPathComponent("does-not-exist.jar")
        XCTAssertEqual(JarInspector().inspectKind(jar: missing), .unknown)
    }
}
