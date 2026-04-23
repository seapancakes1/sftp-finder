import XCTest
import ZIPFoundation
@testable import MoorMinecraft
@testable import MoorCore

final class JarsDropHandlerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jars-drop-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeEmptyJar(name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let archive = try Archive(url: url, accessMode: .create)
        // Empty jar is valid — it's just a zip with no entries.
        _ = archive
        return url
    }

    private func makeFolderWithJars(folderName: String, jarNames: [String]) throws -> URL {
        let folder = tempDir.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for jar in jarNames {
            _ = try makeEmptyJar(name: "\(folderName)/\(jar)")
        }
        return folder
    }

    private func makeZipContainingJars(zipName: String, jarNames: [String]) throws -> URL {
        let zipURL = tempDir.appendingPathComponent(zipName)
        let archive = try Archive(url: zipURL, accessMode: .create)
        for jar in jarNames {
            let body = Data("stub".utf8)
            try archive.addEntry(with: jar, type: .file, uncompressedSize: Int64(body.count)) { pos, size in
                let start = Int(pos); let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return zipURL
    }

    private func connection() -> ServerConnection {
        ServerConnection(
            nickname: "test",
            networkProtocol: .sftp,
            host: "example.com",
            port: 22,
            username: "u",
            authentication: .password(keychainReference: "x"),
            defaultRemotePath: "/srv"
        )
    }

    func testClaimsLooseJars() throws {
        let jar = try makeEmptyJar(name: "mod.jar")
        let handler = JarsDropHandler()
        XCTAssertTrue(handler.canHandle(fileURLs: [jar]))
        let action = handler.resolve(fileURLs: [jar], connection: connection())
        if case .uploadJars = action?.kind {} else { XCTFail("expected .uploadJars") }
    }

    func testClaimsFolderOfJars() throws {
        let folder = try makeFolderWithJars(folderName: "mods", jarNames: ["a.jar", "b.jar"])
        XCTAssertTrue(JarsDropHandler().canHandle(fileURLs: [folder]))
    }

    func testClaimsZipOfJars() throws {
        let zip = try makeZipContainingJars(zipName: "bundle.zip", jarNames: ["mod1.jar", "mod2.jar"])
        XCTAssertTrue(JarsDropHandler().canHandle(fileURLs: [zip]))
    }

    func testRejectsMrpack() throws {
        let mrpack = try makeZipContainingJars(zipName: "pack.mrpack", jarNames: ["mod.jar"])
        // .mrpack has priority with the modpack handler; jars handler must decline.
        XCTAssertFalse(JarsDropHandler().canHandle(fileURLs: [mrpack]))
    }

    func testRejectsRandomFile() throws {
        let readme = tempDir.appendingPathComponent("README.txt")
        try Data("hi".utf8).write(to: readme)
        XCTAssertFalse(JarsDropHandler().canHandle(fileURLs: [readme]))
    }

    func testExpandsLooseJarsToItself() throws {
        let jar = try makeEmptyJar(name: "a.jar")
        let expanded = try JarsDropHandler().expandToJarURLs(
            sources: [jar],
            tempRoot: tempDir.appendingPathComponent("expand-\(UUID().uuidString)")
        )
        XCTAssertEqual(expanded, [jar])
    }

    func testExpandsFolderToTopLevelJars() throws {
        let folder = try makeFolderWithJars(folderName: "mods", jarNames: ["a.jar", "b.jar"])
        let expanded = try JarsDropHandler().expandToJarURLs(
            sources: [folder],
            tempRoot: tempDir.appendingPathComponent("expand-\(UUID().uuidString)")
        )
        XCTAssertEqual(expanded.map { $0.lastPathComponent }.sorted(), ["a.jar", "b.jar"])
    }

    func testExpandsZipByExtractingJars() throws {
        let zip = try makeZipContainingJars(zipName: "bundle.zip", jarNames: ["foo.jar", "bar.jar"])
        let expanded = try JarsDropHandler().expandToJarURLs(
            sources: [zip],
            tempRoot: tempDir.appendingPathComponent("expand-\(UUID().uuidString)")
        )
        XCTAssertEqual(expanded.map { $0.lastPathComponent }.sorted(), ["bar.jar", "foo.jar"])
        // Extracted files should actually exist on disk.
        for url in expanded {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    // MARK: - Target inference (M7)

    private func makeJarWithEntries(name: String, entries: [(path: String, body: Data)]) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, body) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(body.count)) { pos, size in
                let start = Int(pos); let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return url
    }

    func testInferTarget_allPlugins_routesToPlugins() throws {
        let a = try makeJarWithEntries(
            name: "EssentialsX.jar",
            entries: [("plugin.yml", Data("name: EssentialsX".utf8))]
        )
        let b = try makeJarWithEntries(
            name: "LuckPerms.jar",
            entries: [("paper-plugin.yml", Data("name: LuckPerms".utf8))]
        )
        let target = JarsDropHandler().inferTarget(fileURLs: [a, b], connection: connection())
        XCTAssertEqual(target, .plugins)
    }

    func testInferTarget_allMods_routesToMods() throws {
        let a = try makeJarWithEntries(
            name: "sodium.jar",
            entries: [("fabric.mod.json", Data(#"{ "schemaVersion": 1 }"#.utf8))]
        )
        let b = try makeJarWithEntries(
            name: "jei.jar",
            entries: [("META-INF/mods.toml", Data("[[mods]]\nmodId=\"jei\"".utf8))]
        )
        let target = JarsDropHandler().inferTarget(fileURLs: [a, b], connection: connection())
        XCTAssertEqual(target, .mods)
    }

    func testInferTarget_mixed_routesByMajority() throws {
        let plugin = try makeJarWithEntries(
            name: "plug.jar",
            entries: [("plugin.yml", Data("name: P".utf8))]
        )
        let mod1 = try makeJarWithEntries(
            name: "mod1.jar",
            entries: [("fabric.mod.json", Data(#"{ "schemaVersion": 1 }"#.utf8))]
        )
        let mod2 = try makeJarWithEntries(
            name: "mod2.jar",
            entries: [("fabric.mod.json", Data(#"{ "schemaVersion": 1 }"#.utf8))]
        )
        let target = JarsDropHandler().inferTarget(
            fileURLs: [plugin, mod1, mod2],
            connection: connection()
        )
        // Majority-mod → mods.
        XCTAssertEqual(target, .mods)
    }

    func testInferTarget_allUnknown_defaultsToMods() throws {
        let a = try makeEmptyJar(name: "mystery-a.jar")
        let b = try makeEmptyJar(name: "mystery-b.jar")
        let target = JarsDropHandler().inferTarget(fileURLs: [a, b], connection: connection())
        XCTAssertEqual(target, .mods)
    }

    func testInferTarget_folderDrop_defaultsToMods() throws {
        // Folders aren't expanded at drop time, so even if the contained
        // jars would be plugins, target stays at the server-presence
        // fallback (mods here since no cached detection).
        let folder = try makeFolderWithJars(folderName: "drop", jarNames: ["a.jar", "b.jar"])
        let target = JarsDropHandler().inferTarget(fileURLs: [folder], connection: connection())
        XCTAssertEqual(target, .mods)
    }
}
