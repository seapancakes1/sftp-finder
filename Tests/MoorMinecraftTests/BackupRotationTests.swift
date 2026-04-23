import XCTest
@testable import MoorCore
@testable import MoorMinecraft

final class BackupRotationTests: XCTestCase {

    func test_keepsMostRecentNPerPolicy_prunesOlder() async throws {
        // Seven scan backups + three modpack backups. Policies: keep 5
        // scans, keep 2 modpacks. Expect 2 scans pruned, 1 modpack pruned.
        let client = FakeClient(tree: [
            "/mc/backups": [
                .dir("moor-scan-2026-04-20T09-00-00"),
                .dir("moor-scan-2026-04-20T10-00-00"),
                .dir("moor-scan-2026-04-20T11-00-00"),
                .dir("moor-scan-2026-04-20T12-00-00"),
                .dir("moor-scan-2026-04-20T13-00-00"),
                .dir("moor-scan-2026-04-20T14-00-00"),
                .dir("moor-scan-2026-04-20T15-00-00"),
                .dir("moor-modpack-2026-04-10T00-00-00"),
                .dir("moor-modpack-2026-04-11T00-00-00"),
                .dir("moor-modpack-2026-04-12T00-00-00"),
            ],
            "/mc/backups/moor-scan-2026-04-20T09-00-00": [.file("a.jar")],
            "/mc/backups/moor-scan-2026-04-20T10-00-00": [.file("a.jar")],
            "/mc/backups/moor-modpack-2026-04-10T00-00-00": [.file("x.jar")],
        ])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/mc/backups",
            client: client,
            policies: [
                .init(kindPrefix: "moor-scan-", keepCount: 5),
                .init(kindPrefix: "moor-modpack-", keepCount: 2),
            ]
        )
        XCTAssertEqual(pruned["moor-scan-"], 2)
        XCTAssertEqual(pruned["moor-modpack-"], 1)
        // The two oldest scan folders + oldest modpack folder got removed.
        XCTAssertTrue(client.removedPaths.contains("/mc/backups/moor-scan-2026-04-20T09-00-00"))
        XCTAssertTrue(client.removedPaths.contains("/mc/backups/moor-scan-2026-04-20T10-00-00"))
        XCTAssertTrue(client.removedPaths.contains("/mc/backups/moor-modpack-2026-04-10T00-00-00"))
        XCTAssertFalse(client.removedPaths.contains("/mc/backups/moor-scan-2026-04-20T15-00-00"))
    }

    func test_fewerEntriesThanKeepCount_noop() async throws {
        let client = FakeClient(tree: [
            "/mc/backups": [
                .dir("moor-scan-2026-04-20T09-00-00"),
                .dir("moor-scan-2026-04-20T10-00-00"),
            ]
        ])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/mc/backups",
            client: client,
            policies: [.init(kindPrefix: "moor-scan-", keepCount: 5)]
        )
        XCTAssertTrue(pruned.isEmpty)
        XCTAssertTrue(client.removedPaths.isEmpty)
    }

    func test_missingBackupsDir_returnsEmpty_noThrow() async throws {
        let client = FakeClient(tree: [:], listFailingPaths: ["/mc/backups"])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/mc/backups",
            client: client
        )
        XCTAssertTrue(pruned.isEmpty)
        XCTAssertTrue(client.removedPaths.isEmpty)
    }

    func test_ignoresEntriesWithDifferentPrefix() async throws {
        let client = FakeClient(tree: [
            "/backups": [
                .dir("moor-scan-2026-04-01T00-00-00"),
                .dir("moor-scan-2026-04-02T00-00-00"),
                .dir("moor-scan-2026-04-03T00-00-00"),
                .dir("moor-configs-2026-04-04T00-00-00"),   // not in default policies
                .dir("random-backup"),                      // user-created, untouched
                .file("loose-file.zip"),                    // not a dir, untouched
            ]
        ])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/backups",
            client: client,
            policies: [.init(kindPrefix: "moor-scan-", keepCount: 2)]
        )
        XCTAssertEqual(pruned["moor-scan-"], 1)
        // Only the oldest scan got pruned.
        XCTAssertEqual(client.removedPaths, ["/backups/moor-scan-2026-04-01T00-00-00"])
    }

    func test_sortsByLexicographicName_newestLast() async throws {
        // ISO-8601 timestamps compare lexicographically == chronologically.
        // Pass names in random order; rotation should still pick the
        // oldest for pruning.
        let client = FakeClient(tree: [
            "/backups": [
                .dir("moor-scan-2026-04-20T15-00-00"),
                .dir("moor-scan-2026-04-20T09-00-00"),  // oldest
                .dir("moor-scan-2026-04-20T13-00-00"),
            ]
        ])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/backups",
            client: client,
            policies: [.init(kindPrefix: "moor-scan-", keepCount: 2)]
        )
        XCTAssertEqual(pruned["moor-scan-"], 1)
        XCTAssertEqual(client.removedPaths, ["/backups/moor-scan-2026-04-20T09-00-00"])
    }

    func test_trailingSlashOnRoot_doesNotDoubleSlashChildren() async throws {
        let client = FakeClient(tree: [
            "/mc/backups/": [
                .dir("moor-scan-2026-04-20T09-00-00"),
                .dir("moor-scan-2026-04-20T10-00-00"),
            ]
        ])
        let pruned = await BackupRotation().apply(
            rootBackupsPath: "/mc/backups/",
            client: client,
            policies: [.init(kindPrefix: "moor-scan-", keepCount: 1)]
        )
        XCTAssertEqual(pruned["moor-scan-"], 1)
        // Child path should not have double-slash.
        XCTAssertTrue(client.removedPaths.contains("/mc/backups/moor-scan-2026-04-20T09-00-00"))
        XCTAssertFalse(client.removedPaths.contains(where: { $0.contains("//") }))
    }
}

// MARK: - Fake client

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

    private var tree: [String: [Entry]]
    private let listFailingPaths: Set<String>
    private(set) var removedPaths: [String] = []

    init(tree: [String: [Entry]], listFailingPaths: Set<String> = []) {
        self.tree = tree
        self.listFailingPaths = listFailingPaths
    }

    func connect() async throws {}
    func disconnect() async {}

    func listDirectory(at path: String) async throws -> [RemoteFile] {
        if listFailingPaths.contains(path) { throw FakeError.notFound }
        let entries = tree[path] ?? tree[Self.trimTrailingSlash(path)] ?? []
        return entries.map { entry in
            let trimmed = Self.trimTrailingSlash(path)
            let fullPath = trimmed.isEmpty ? "/\(entry.name)" : "\(trimmed)/\(entry.name)"
            switch entry {
            case .dir:
                return RemoteFile(path: fullPath, name: entry.name, size: 0,
                                  modifiedAt: nil, isDirectory: true, permissions: nil)
            case .file(_, let size):
                return RemoteFile(path: fullPath, name: entry.name, size: size,
                                  modifiedAt: nil, isDirectory: false, permissions: nil)
            }
        }
    }

    func downloadFile(at remotePath: String, to localURL: URL) async throws {}
    func uploadFile(at localURL: URL, to remotePath: String) async throws {}
    func createDirectory(at path: String) async throws {}
    func rename(from oldPath: String, to newPath: String) async throws {}
    func remove(at path: String) async throws {
        removedPaths.append(path)
        // Also evict from our fake tree so recursive walks see it gone.
        tree.removeValue(forKey: path)
    }

    enum FakeError: Error { case notFound }

    private static func trimTrailingSlash(_ s: String) -> String {
        s.hasSuffix("/") && s.count > 1 ? String(s.dropLast()) : s
    }
}
