import XCTest
@testable import MoorMinecraft
@testable import MoorCore

final class MinecraftServerTypeDetectorTests: XCTestCase {
    // MARK: - Fixtures

    private func connection() -> ServerConnection {
        ServerConnection(
            nickname: "test",
            networkProtocol: .sftp,
            host: "example.com",
            port: 22,
            username: "user",
            authentication: .password(keychainReference: "x"),
            defaultRemotePath: "/mc"
        )
    }

    private func detect(rootEntries: [StubClient.Entry]) async throws -> MinecraftDetection? {
        let client = StubClient(entries: ["/mc": rootEntries])
        return try await MinecraftServerTypeDetector().detect(
            connection: connection(),
            client: client,
            rootPath: "/mc"
        )
    }

    // MARK: - Threshold

    func testDetectsWithTwoSignals() async throws {
        let detection = try await detect(rootEntries: [
            .dir("mods"),
            .file("server.properties")
        ])
        XCTAssertNotNil(detection)
        XCTAssertTrue(detection?.existingFolders.contains(.mods) ?? false)
    }

    func testRejectsBelowThreshold() async throws {
        let detection = try await detect(rootEntries: [.file("server.properties")])
        XCTAssertNil(detection, "Single signal should not trigger Minecraft detection")
    }

    func testIgnoresSignalsWithWrongFileType() async throws {
        // A FILE named "mods" should not count as the mods/ folder.
        let detection = try await detect(rootEntries: [
            .file("mods"),
            .file("server.properties")
        ])
        XCTAssertNil(detection)
    }

    // MARK: - Engine classification

    func testPopulatesFabricEngine() async throws {
        let detection = try await detect(rootEntries: [
            .dir("mods"),
            .dir("config"),
            .file("fabric-server-launch.jar"),
            .file("server.properties")
        ])
        XCTAssertEqual(detection?.engine, .fabric)
    }

    func testPopulatesForgeEngine() async throws {
        let detection = try await detect(rootEntries: [
            .dir("mods"),
            .dir("config"),
            .file("forge-1.20.1-47.1.0.jar")
        ])
        XCTAssertEqual(detection?.engine, .forge)
    }

    func testEnginesNilWhenNoJarsPresent() async throws {
        let detection = try await detect(rootEntries: [
            .dir("plugins"),
            .dir("world")
        ])
        XCTAssertNotNil(detection)
        XCTAssertNil(detection?.engine)
    }

    // MARK: - Folder set

    func testPopulatesExistingFoldersSet() async throws {
        let detection = try await detect(rootEntries: [
            .dir("mods"),
            .dir("plugins"),
            .dir("world"),
            .dir("world_nether"),
            .dir("config")
        ])
        let expected: Set<MinecraftDetection.MinecraftFolder> = [.mods, .plugins, .world, .worldNether, .config]
        XCTAssertEqual(detection?.existingFolders, expected)
    }

    // MARK: - Protected paths

    func testProtectedPathsIncludeWorldAndConfig() async throws {
        let detection = try await detect(rootEntries: [
            .dir("world"),
            .dir("config"),
            .file("eula.txt")
        ])
        let unwrapped = try XCTUnwrap(detection)
        let paths = MinecraftProtectedPaths.paths(for: connection(), detection: unwrapped)
        XCTAssertEqual(Set(paths.map(\.path)), ["/mc/world", "/mc/config"])

        let world = paths.first(where: { $0.humanName == "World" })
        XCTAssertEqual(world?.requiresTypedConfirmation, true)

        let config = paths.first(where: { $0.humanName == "Config" })
        XCTAssertEqual(config?.requiresTypedConfirmation, false)
    }

    func testProtectedPathsSkipAbsentFolders() async throws {
        let detection = try await detect(rootEntries: [
            .dir("mods"),
            .file("server.properties")
        ])
        let unwrapped = try XCTUnwrap(detection)
        let paths = MinecraftProtectedPaths.paths(for: connection(), detection: unwrapped)
        XCTAssertTrue(paths.isEmpty, "No world/config => no protected paths")
    }
}

// MARK: - Stub client

private final class StubClient: RemoteFileClient, @unchecked Sendable {
    enum Entry {
        case dir(String)
        case file(String, size: Int64 = 100)

        var name: String {
            switch self {
            case .dir(let name): return name
            case .file(let name, _): return name
            }
        }
    }

    private let entriesByPath: [String: [Entry]]

    init(entries: [String: [Entry]]) {
        self.entriesByPath = entries
    }

    func connect() async throws {}
    func disconnect() async {}

    func listDirectory(at path: String) async throws -> [RemoteFile] {
        let entries = entriesByPath[path] ?? []
        return entries.map { entry in
            let name = entry.name
            let fullPath = path.hasSuffix("/") ? path + name : path + "/" + name
            switch entry {
            case .dir:
                return RemoteFile(path: fullPath, name: name, size: 0, modifiedAt: nil, isDirectory: true, permissions: nil)
            case .file(_, let size):
                return RemoteFile(path: fullPath, name: name, size: size, modifiedAt: nil, isDirectory: false, permissions: nil)
            }
        }
    }

    func downloadFile(at remotePath: String, to localURL: URL) async throws {
        fatalError("Not used in these tests")
    }

    func uploadFile(at localURL: URL, to remotePath: String) async throws {
        fatalError("Not used in these tests")
    }

    func createDirectory(at path: String) async throws {
        fatalError("Not used in these tests")
    }

    func remove(at path: String) async throws {
        fatalError("Not used in these tests")
    }

    func rename(from oldPath: String, to newPath: String) async throws {
        fatalError("Not used in these tests")
    }
}
