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
}
