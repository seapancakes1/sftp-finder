import XCTest
import ZIPFoundation
import CryptoKit
@testable import MoorMinecraft
@testable import MoorCore

final class ModpackInstallerTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modpack-installer-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func writeBody(_ content: String) throws -> (url: URL, sha512: String) {
        let url = tempDir.appendingPathComponent("payload-\(UUID().uuidString)")
        try Data(content.utf8).write(to: url)
        let digest = try HashVerifier.sha512Hex(of: url)
        return (url, digest)
    }

    private func makeMRPack(indexJSON: String, overrides: [(path: String, body: Data)] = []) throws -> URL {
        let url = tempDir.appendingPathComponent("\(UUID().uuidString).mrpack")
        let archive = try Archive(url: url, accessMode: .create)
        let indexData = Data(indexJSON.utf8)
        try archive.addEntry(with: "modrinth.index.json", type: .file, uncompressedSize: Int64(indexData.count)) { pos, size in
            let start = Int(pos); let end = min(start + size, indexData.count)
            return indexData.subdata(in: start..<end)
        }
        for (path, body) in overrides {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(body.count)) { pos, size in
                let start = Int(pos); let end = min(start + size, body.count)
                return body.subdata(in: start..<end)
            }
        }
        return url
    }

    private func makeConnection() -> ServerConnection {
        ServerConnection(
            nickname: "test",
            networkProtocol: .sftp,
            host: "example.com",
            port: 22,
            username: "user",
            authentication: .password(keychainReference: "x"),
            defaultRemotePath: "/srv"
        )
    }

    // MARK: - Tests

    func testInstallsServerRequiredFileAndRejectsUnsupported() async throws {
        let serverJar = try writeBody("server-jar-contents")
        let clientJar = try writeBody("client-jar-contents")

        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "Test",
          "files": [
            {
              "path": "mods/server.jar",
              "hashes": { "sha1": "ignored", "sha512": "\(serverJar.sha512)" },
              "env": { "client": "required", "server": "required" },
              "downloads": ["https://example.com/server.jar"],
              "fileSize": 10
            },
            {
              "path": "mods/client.jar",
              "hashes": { "sha1": "ignored", "sha512": "\(clientJar.sha512)" },
              "env": { "client": "required", "server": "unsupported" },
              "downloads": ["https://example.com/client.jar"],
              "fileSize": 10
            }
          ],
          "dependencies": { "minecraft": "1.20.1", "fabric-loader": "0.15.0" }
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json)

        let downloader = StubDownloader(payloads: [
            URL(string: "https://example.com/server.jar")!: serverJar.url,
            URL(string: "https://example.com/client.jar")!: clientJar.url
        ])
        let client = StubClient()
        let reader = MRPackReader()
        let index = try reader.readIndex(from: mrpackURL)
        let installer = ModpackInstaller(downloader: downloader, reader: reader)

        let summary = await installer.install(
            index: index,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 2,
            progress: { _ in }
        )

        XCTAssertEqual(summary.installed, 1)
        XCTAssertEqual(summary.skippedClientOnly, 1)
        XCTAssertEqual(summary.failures.count, 0)

        let uploaded = await client.uploaded
        XCTAssertEqual(uploaded.map(\.remotePath), ["/srv/mods/server.jar"])
    }

    func testSHA512MismatchReportsFailureAndContinues() async throws {
        let goodJar = try writeBody("good")
        let badJar = try writeBody("actual-bytes-not-matching")

        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "Test",
          "files": [
            {
              "path": "mods/good.jar",
              "hashes": { "sha1": "_", "sha512": "\(goodJar.sha512)" },
              "downloads": ["https://example.com/good.jar"],
              "fileSize": 10
            },
            {
              "path": "mods/bad.jar",
              "hashes": { "sha1": "_", "sha512": "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" },
              "downloads": ["https://example.com/bad.jar"],
              "fileSize": 10
            }
          ],
          "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json)

        let downloader = StubDownloader(payloads: [
            URL(string: "https://example.com/good.jar")!: goodJar.url,
            URL(string: "https://example.com/bad.jar")!: badJar.url
        ])
        let client = StubClient()
        let index = try MRPackReader().readIndex(from: mrpackURL)
        let installer = ModpackInstaller(downloader: downloader)

        let summary = await installer.install(
            index: index,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/",
            concurrency: 2,
            progress: { _ in }
        )

        XCTAssertEqual(summary.installed, 1)
        XCTAssertEqual(summary.failures.count, 1)
        XCTAssertTrue(summary.failures[0].path.contains("bad.jar"))
        if case .failed(let reason) = summary.failures[0].status {
            XCTAssertTrue(reason.contains("SHA512"))
        } else {
            XCTFail("Expected failed status")
        }
    }

    func testCopiesOverridesInOrder() async throws {
        let override = Data("override-bytes".utf8)
        let serverOverride = Data("server-override-bytes".utf8)
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "Test",
          "files": [],
          "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json, overrides: [
            ("overrides/config/foo.json", override),
            ("server-overrides/config/foo.json", serverOverride),
            ("client-overrides/options.txt", Data("ignored".utf8))
        ])

        let downloader = StubDownloader(payloads: [:])
        let client = StubClient()
        let index = try MRPackReader().readIndex(from: mrpackURL)
        let installer = ModpackInstaller(downloader: downloader)

        let summary = await installer.install(
            index: index,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 4,
            progress: { _ in }
        )

        XCTAssertEqual(summary.overridesCopied, 2, "Only overrides/ and server-overrides/ should be copied")
        let uploaded = await client.uploaded
        XCTAssertEqual(uploaded.count, 2)
        // overrides/ first, server-overrides/ second (overwrites)
        XCTAssertEqual(uploaded[0].remotePath, "/srv/config/foo.json")
        XCTAssertEqual(uploaded[1].remotePath, "/srv/config/foo.json")
        // Last write should be the server-override bytes
        let lastBytes = uploaded[1].bytes
        XCTAssertEqual(lastBytes, serverOverride)
    }

    func testMissingDownloadURLReportsFailure() async throws {
        let payload = try writeBody("anything")
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "Test",
          "files": [
            {
              "path": "mods/x.jar",
              "hashes": { "sha1": "_", "sha512": "\(payload.sha512)" },
              "downloads": [],
              "fileSize": 10
            }
          ],
          "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json)
        let installer = ModpackInstaller(downloader: StubDownloader(payloads: [:]))

        let summary = await installer.install(
            index: try MRPackReader().readIndex(from: mrpackURL),
            mrpackURL: mrpackURL,
            client: StubClient(),
            rootPath: "/",
            concurrency: 1,
            progress: { _ in }
        )

        XCTAssertEqual(summary.installed, 0)
        XCTAssertEqual(summary.failures.count, 1)
    }
}

// MARK: - Stubs

private final class StubDownloader: FileDownloading, @unchecked Sendable {
    /// Map of request URL → the local file we should hand back. The stub
    /// copies the file to a new temp location each call so the installer can
    /// safely delete its returned URL.
    private let payloads: [URL: URL]

    init(payloads: [URL: URL]) {
        self.payloads = payloads
    }

    func download(_ url: URL) async throws -> URL {
        guard let source = payloads[url] else {
            throw URLError(.fileDoesNotExist)
        }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-download-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }
}

private actor StubClient: RemoteFileClient {
    struct Upload: Equatable {
        let remotePath: String
        let bytes: Data
    }

    private(set) var uploaded: [Upload] = []
    private(set) var createdDirectories: [String] = []

    func connect() async throws {}
    func disconnect() async {}

    func listDirectory(at path: String) async throws -> [RemoteFile] { [] }

    func downloadFile(at remotePath: String, to localURL: URL) async throws {
        fatalError("not used")
    }

    func uploadFile(at localURL: URL, to remotePath: String) async throws {
        let data = try Data(contentsOf: localURL)
        uploaded.append(Upload(remotePath: remotePath, bytes: data))
    }

    func createDirectory(at path: String) async throws {
        createdDirectories.append(path)
    }

    func remove(at path: String) async throws {
        fatalError("not used")
    }

    func rename(from oldPath: String, to newPath: String) async throws {
        fatalError("not used")
    }
}
