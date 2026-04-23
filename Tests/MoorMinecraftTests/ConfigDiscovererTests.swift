import XCTest
@testable import MoorCore
@testable import MoorMinecraft

final class ConfigDiscovererTests: XCTestCase {

    func test_serverFiles_picksUpKnownExtensions() async {
        let client = FakeClient(tree: [
            "/mc": [
                .file("server.properties"), .file("eula.txt"),
                .file("paper-global.yml"), .file("bukkit.yml"),
                .file("server.jar"), .file("logs"), .file("ops.json"),
            ]
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [],
            client: client
        )
        let names = tree.serverFiles.map(\.name).sorted()
        XCTAssertEqual(names, ["bukkit.yml", "eula.txt", "ops.json", "paper-global.yml", "server.properties"])
        XCTAssertTrue(tree.plugins.isEmpty)
        XCTAssertTrue(tree.modConfigs.isEmpty)
    }

    func test_plugins_oneBucketPerDirectory() async {
        let client = FakeClient(tree: [
            "/mc": [.dir("plugins")],
            "/mc/plugins": [.dir("EssentialsX"), .dir("LuckPerms"), .file("PluginA.jar")],
            "/mc/plugins/EssentialsX": [.file("config.yml"), .file("kits.yml"), .file("en.yml")],
            "/mc/plugins/LuckPerms": [.file("config.yml")],
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [.plugins],
            client: client
        )
        XCTAssertEqual(tree.plugins.map(\.pluginName), ["EssentialsX", "LuckPerms"])
        XCTAssertEqual(tree.plugins[0].files.count, 3)
        XCTAssertEqual(tree.plugins[1].files.count, 1)
    }

    func test_plugins_dotPrefixedDirsSkipped() async {
        let client = FakeClient(tree: [
            "/mc": [.dir("plugins")],
            "/mc/plugins": [.dir("EssentialsX"), .dir(".hidden")],
            "/mc/plugins/EssentialsX": [.file("config.yml")],
            "/mc/plugins/.hidden": [.file("secret.yml")],
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [.plugins],
            client: client
        )
        XCTAssertEqual(tree.plugins.map(\.pluginName), ["EssentialsX"])
    }

    func test_modConfigs_recursesWithinDepthCap() async {
        let client = FakeClient(tree: [
            "/mc": [.dir("config")],
            "/mc/config": [
                .file("sodium-options.json"),
                .dir("entityculling"),
                .dir("deep1"),
            ],
            "/mc/config/entityculling": [.file("config.toml")],
            "/mc/config/deep1": [.dir("deep2")],
            "/mc/config/deep1/deep2": [.dir("deep3")],
            "/mc/config/deep1/deep2/deep3": [.file("tooDeep.json")],
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [.config],
            client: client
        )
        let names = Set(tree.modConfigs.map(\.displayName))
        XCTAssertTrue(names.contains("sodium-options.json"))
        XCTAssertTrue(names.contains("entityculling/config.toml"))
        // Depth cap = 3. `/config/deep1/deep2/deep3/tooDeep.json` is at
        // relative depth 3, meaning we'd need to descend into deep3
        // (depth 0→1→2→3). That exceeds the cap so tooDeep.json is NOT
        // discovered. This keeps the walk bounded on pathological trees.
        XCTAssertFalse(names.contains(where: { $0.hasSuffix("tooDeep.json") }),
                       "expected depth cap to exclude deeply-nested files")
    }

    func test_modConfigs_skipsWorldDirs() async {
        let client = FakeClient(tree: [
            "/mc": [.dir("config")],
            "/mc/config": [.dir("world"), .file("normal.json")],
            "/mc/config/world": [.file("shouldNotAppear.json")],
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [.config],
            client: client
        )
        let names = Set(tree.modConfigs.map(\.displayName))
        XCTAssertTrue(names.contains("normal.json"))
        XCTAssertFalse(names.contains(where: { $0.contains("shouldNotAppear") }))
    }

    func test_noConfigFolder_returnsEmptyModConfigs() async {
        let client = FakeClient(tree: ["/mc": [.file("server.properties")]])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [],   // no .config in set
            client: client
        )
        XCTAssertTrue(tree.modConfigs.isEmpty)
    }

    func test_formatInferredPerFile() async {
        let client = FakeClient(tree: [
            "/mc": [.file("server.properties"), .file("paper-global.yml"), .file("opts.json"), .file("neoforge.toml")]
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [],
            client: client
        )
        let map = Dictionary(uniqueKeysWithValues: tree.serverFiles.map { ($0.name, $0.format) })
        XCTAssertEqual(map["server.properties"], .javaProperties)
        XCTAssertEqual(map["paper-global.yml"], .yaml)
        XCTAssertEqual(map["opts.json"], .json)
        XCTAssertEqual(map["neoforge.toml"], .toml)
    }

    func test_sortedAlphabetically() async {
        let client = FakeClient(tree: [
            "/mc": [.file("zeta.yml"), .file("alpha.yml"), .file("mike.yml")]
        ])
        let tree = await ConfigDiscoverer().discover(
            rootPath: "/mc",
            existingFolders: [],
            client: client
        )
        XCTAssertEqual(tree.serverFiles.map(\.name), ["alpha.yml", "mike.yml", "zeta.yml"])
    }
}

// MARK: - Fake RemoteFileClient

private final class FakeClient: RemoteFileClient, @unchecked Sendable {
    enum Entry {
        case dir(String)
        case file(String, size: Int64 = 10)

        var name: String {
            switch self {
            case .dir(let n): return n
            case .file(let n, _): return n
            }
        }
    }

    private let tree: [String: [Entry]]

    init(tree: [String: [Entry]]) {
        self.tree = tree
    }

    func connect() async throws {}
    func disconnect() async {}
    func listDirectory(at path: String) async throws -> [RemoteFile] {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let entries = tree[trimmed] ?? []
        return entries.map { entry in
            let full = trimmed.isEmpty ? "/\(entry.name)" : "\(trimmed)/\(entry.name)"
            switch entry {
            case .dir:
                return RemoteFile(path: full, name: entry.name, size: 0,
                                  modifiedAt: nil, isDirectory: true, permissions: nil)
            case .file(_, let size):
                return RemoteFile(path: full, name: entry.name, size: size,
                                  modifiedAt: nil, isDirectory: false, permissions: nil)
            }
        }
    }
    func downloadFile(at remotePath: String, to localURL: URL) async throws {}
    func uploadFile(at localURL: URL, to remotePath: String) async throws {}
    func createDirectory(at path: String) async throws {}
    func rename(from oldPath: String, to newPath: String) async throws {}
    func remove(at path: String) async throws {}
}
