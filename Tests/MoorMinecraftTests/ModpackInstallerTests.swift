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

    private func planForInstallingAll(_ index: ModrinthIndex, rootPath: String) -> ModUpdatePlan {
        let selected = index.files.filter { $0.shouldInstallOnServer }
        return ModUpdatePlanner.plan(selected: selected, existing: [], rootPath: rootPath)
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
              "hashes": { "sha1": "_", "sha512": "\(serverJar.sha512)" },
              "env": { "client": "required", "server": "required" },
              "downloads": ["https://example.com/server.jar"],
              "fileSize": 10
            },
            {
              "path": "mods/client.jar",
              "hashes": { "sha1": "_", "sha512": "\(clientJar.sha512)" },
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
        let index = try MRPackReader().readIndex(from: mrpackURL)
        let plan = planForInstallingAll(index, rootPath: "/srv")
        let installer = ModpackInstaller(downloader: downloader)

        let summary = await installer.install(
            plan: plan,
            includeOverrides: true,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 2,
            backupDestination: nil,
            progress: { _ in }
        )

        XCTAssertEqual(summary.installed, 1)
        XCTAssertEqual(summary.updated, 0)
        XCTAssertEqual(summary.failures.count, 0)
        let uploaded = await client.uploaded
        XCTAssertEqual(uploaded.map(\.remotePath), ["/srv/mods/server.jar"])
    }

    func testSHA512MismatchReportsFailureAndContinues() async throws {
        let goodJar = try writeBody("good")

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
        let badJar = try writeBody("actual-bytes-not-matching")

        let downloader = StubDownloader(payloads: [
            URL(string: "https://example.com/good.jar")!: goodJar.url,
            URL(string: "https://example.com/bad.jar")!: badJar.url
        ])
        let client = StubClient()
        let index = try MRPackReader().readIndex(from: mrpackURL)
        let plan = planForInstallingAll(index, rootPath: "/")
        let installer = ModpackInstaller(downloader: downloader)

        let summary = await installer.install(
            plan: plan,
            includeOverrides: true,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/",
            concurrency: 2,
            backupDestination: nil,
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

    func testCopiesOverridesInOrderWhenIncluded() async throws {
        let override = Data("override-bytes".utf8)
        let serverOverride = Data("server-override-bytes".utf8)
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "Test",
          "files": [], "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json, overrides: [
            ("overrides/config/foo.json", override),
            ("server-overrides/config/foo.json", serverOverride),
            ("client-overrides/options.txt", Data("ignored".utf8))
        ])

        let installer = ModpackInstaller(downloader: StubDownloader(payloads: [:]))
        let client = StubClient()
        let plan = ModUpdatePlan(decisions: [], backupTargets: [])
        let summary = await installer.install(
            plan: plan,
            includeOverrides: true,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 4,
            backupDestination: nil,
            progress: { _ in }
        )
        XCTAssertEqual(summary.overridesCopied, 2)
        let uploaded = await client.uploaded
        XCTAssertEqual(uploaded.count, 2)
        XCTAssertEqual(uploaded.last?.bytes, serverOverride)
    }

    func testOverridesSkippedWhenDisabled() async throws {
        let json = """
        {"formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "T", "files": [], "dependencies": {}}
        """
        let mrpackURL = try makeMRPack(indexJSON: json, overrides: [
            ("overrides/foo.txt", Data("a".utf8))
        ])
        let installer = ModpackInstaller(downloader: StubDownloader(payloads: [:]))
        let client = StubClient()
        let summary = await installer.install(
            plan: ModUpdatePlan(decisions: [], backupTargets: []),
            includeOverrides: false,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/",
            concurrency: 1,
            backupDestination: nil,
            progress: { _ in }
        )
        XCTAssertEqual(summary.overridesCopied, 0)
        let uploaded = await client.uploaded
        XCTAssertTrue(uploaded.isEmpty)
    }

    // MARK: - Update flow

    func testUpdateFlowBacksUpRemovesAndReuploads() async throws {
        let newJar = try writeBody("new-sodium-contents")
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "T",
          "files": [
            {
              "path": "mods/sodium-fabric-0.5.8.jar",
              "hashes": { "sha1": "_", "sha512": "\(newJar.sha512)" },
              "env": { "client": "required", "server": "required" },
              "downloads": ["https://example.com/new.jar"],
              "fileSize": 10
            }
          ],
          "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json)
        let index = try MRPackReader().readIndex(from: mrpackURL)

        let oldExisting = ExistingRemoteFile(
            remotePath: "/srv/mods/sodium-fabric-0.5.7.jar",
            filename: "sodium-fabric-0.5.7.jar",
            size: 10,
            sha512: nil
        )
        let plan = ModUpdatePlanner.plan(
            selected: index.files,
            existing: [oldExisting],
            rootPath: "/srv"
        )
        XCTAssertEqual(plan.backupTargets.count, 1)

        let client = StubClient()
        await client.setExistingFile(at: "/srv/mods/sodium-fabric-0.5.7.jar", contents: Data("old-sodium".utf8))

        let downloader = StubDownloader(payloads: [
            URL(string: "https://example.com/new.jar")!: newJar.url
        ])

        let backupURL = tempDir.appendingPathComponent("backup.zip")
        let installer = ModpackInstaller(downloader: downloader)
        let summary = await installer.install(
            plan: plan,
            includeOverrides: false,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 1,
            backupDestination: backupURL,
            progress: { _ in }
        )

        XCTAssertEqual(summary.updated, 1)
        XCTAssertEqual(summary.installed, 0)
        XCTAssertNotNil(summary.backupArchiveURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))

        let removed = await client.removedPaths
        XCTAssertEqual(removed, ["/srv/mods/sodium-fabric-0.5.7.jar"])

        let uploaded = await client.uploaded
        XCTAssertEqual(uploaded.map(\.remotePath), ["/srv/mods/sodium-fabric-0.5.8.jar"])
    }

    func testAlreadyInstalledDecisionsAreCountedAndSkipped() async throws {
        let bodyHash = "e" + String(repeating: "0", count: 127)
        let json = """
        {
          "formatVersion": 1, "game": "minecraft", "versionId": "v", "name": "T",
          "files": [
            {
              "path": "mods/sodium-0.5.8.jar",
              "hashes": { "sha1": "_", "sha512": "\(bodyHash)" },
              "env": { "client": "required", "server": "required" },
              "downloads": ["https://example.com/x.jar"],
              "fileSize": 10
            }
          ],
          "dependencies": {}
        }
        """
        let mrpackURL = try makeMRPack(indexJSON: json)
        let index = try MRPackReader().readIndex(from: mrpackURL)

        // Existing file with matching hash → skip.
        let plan = ModUpdatePlanner.plan(
            selected: index.files,
            existing: [ExistingRemoteFile(
                remotePath: "/srv/mods/sodium-0.5.8.jar",
                filename: "sodium-0.5.8.jar",
                size: 10,
                sha512: bodyHash
            )],
            rootPath: "/srv"
        )
        XCTAssertTrue(plan.backupTargets.isEmpty)
        XCTAssertEqual(plan.filesToUpload.count, 0)

        let installer = ModpackInstaller(downloader: StubDownloader(payloads: [:]))
        let client = StubClient()
        let summary = await installer.install(
            plan: plan,
            includeOverrides: false,
            mrpackURL: mrpackURL,
            client: client,
            rootPath: "/srv",
            concurrency: 1,
            backupDestination: nil,
            progress: { _ in }
        )
        XCTAssertEqual(summary.alreadyInstalled, 1)
        XCTAssertEqual(summary.installed, 0)
        let uploaded = await client.uploaded
        XCTAssertTrue(uploaded.isEmpty)
    }
}

// MARK: - Stubs

private final class StubDownloader: FileDownloading, @unchecked Sendable {
    private let payloads: [URL: URL]

    init(payloads: [URL: URL]) { self.payloads = payloads }

    func download(_ url: URL) async throws -> URL {
        guard let source = payloads[url] else { throw URLError(.fileDoesNotExist) }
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
    private(set) var removedPaths: [String] = []
    private var existingFiles: [String: Data] = [:]

    func connect() async throws {}
    func disconnect() async {}

    func listDirectory(at path: String) async throws -> [RemoteFile] { [] }

    func downloadFile(at remotePath: String, to localURL: URL) async throws {
        let data = existingFiles[remotePath] ?? Data()
        try data.write(to: localURL)
    }

    func uploadFile(at localURL: URL, to remotePath: String) async throws {
        let data = try Data(contentsOf: localURL)
        uploaded.append(Upload(remotePath: remotePath, bytes: data))
    }

    func createDirectory(at path: String) async throws {
        createdDirectories.append(path)
    }

    func remove(at path: String) async throws {
        removedPaths.append(path)
        existingFiles.removeValue(forKey: path)
    }

    func rename(from oldPath: String, to newPath: String) async throws {
        fatalError("not used")
    }

    func setExistingFile(at path: String, contents: Data) {
        existingFiles[path] = contents
    }
}
