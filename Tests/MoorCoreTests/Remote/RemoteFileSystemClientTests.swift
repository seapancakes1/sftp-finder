import XCTest
@testable import MoorCore

final class RemoteFileSystemClientTests: XCTestCase {
    private var fs: FakeRemoteFS!
    private var client: RemoteFileSystemClient!

    override func setUp() {
        fs = FakeRemoteFS()
        fs.mkdir("/srv")
        fs.mkdir("/srv/mods")
        fs.write("/srv/mods/a.jar", "AAAA")
        client = RemoteFileSystemClient(fileSystem: fs)
    }

    func test_listMapsItems() async throws {
        let files = try await client.listDirectory(at: "/srv").sorted { $0.name < $1.name }
        XCTAssertEqual(files.map(\.name), ["mods"])
        XCTAssertEqual(files.first?.isDirectory, true)
        XCTAssertEqual(files.first?.path, "/srv/mods")
        let jars = try await client.listDirectory(at: "/srv/mods")
        XCTAssertEqual(jars.first?.size, 4)
        XCTAssertEqual(jars.first?.isDirectory, false)
    }

    func test_uploadDownloadRoundTrip() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hello".utf8).write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        try await client.uploadFile(at: local, to: "/srv/hello.txt")
        XCTAssertEqual(fs.text("/srv/hello.txt"), "hello")
        let back = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: back) }
        try await client.downloadFile(at: "/srv/hello.txt", to: back)
        XCTAssertEqual(try String(contentsOf: back, encoding: .utf8), "hello")
    }

    func test_removeDeletesFilesAndEmptyFoldersOnly() async throws {
        try await client.remove(at: "/srv/mods/a.jar")
        XCTAssertFalse(fs.exists("/srv/mods/a.jar"))
        try await client.remove(at: "/srv/mods")
        XCTAssertFalse(fs.exists("/srv/mods"))

        fs.mkdir("/srv/world")
        fs.write("/srv/world/level.dat", "x")
        do {
            try await client.remove(at: "/srv/world")
            XCTFail("a non-empty folder must not be removed")
        } catch RemoteError.notEmpty {}
        XCTAssertTrue(fs.exists("/srv/world/level.dat"))
    }

    func test_removeRecursivelyDeletesAFolderWithContents() async throws {
        fs.mkdir("/srv/world")
        fs.mkdir("/srv/world/region")
        fs.write("/srv/world/level.dat", "x")
        fs.write("/srv/world/region/r.0.0.mca", "y")
        try await client.removeRecursively(at: "/srv/world")
        XCTAssertFalse(fs.exists("/srv/world"))
        XCTAssertFalse(fs.exists("/srv/world/region/r.0.0.mca"))
        XCTAssertTrue(fs.exists("/srv/mods/a.jar"))
    }

    func test_createDirectoryFailsWhenItExists() async throws {
        try await client.createDirectory(at: "/srv/backups")
        XCTAssertTrue(fs.exists("/srv/backups"))
        do {
            try await client.createDirectory(at: "/srv/backups")
            XCTFail("expected alreadyExists")
        } catch RemoteError.alreadyExists {}
    }

    func test_connectSurfacesSignInFailures() async throws {
        fs.mode = .authFailure
        do {
            try await client.connect()
            XCTFail("expected authenticationFailed")
        } catch RemoteError.authenticationFailed {}
    }

    func test_disconnectRunsOwnerCleanup() async {
        let ran = LockedBox(false)
        let owned = RemoteFileSystemClient(fileSystem: fs, onDisconnect: { ran.mutate { $0 = true } })
        await owned.disconnect()
        XCTAssertTrue(ran.value)
    }
}
