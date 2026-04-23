import XCTest
@testable import MoorMinecraft

final class ModUpdatePlanTests: XCTestCase {
    private func incoming(
        path: String,
        sha512: String = "a" + String(repeating: "0", count: 127),
        env: ModrinthIndex.FileEntry.Environment? = nil,
        fileSize: Int64 = 100
    ) -> ModrinthIndex.FileEntry {
        ModrinthIndex.FileEntry(
            path: path,
            hashes: .init(sha1: "deadbeef", sha512: sha512),
            env: env,
            downloads: [URL(string: "https://example.com/" + (path as NSString).lastPathComponent)!],
            fileSize: fileSize
        )
    }

    private func existing(
        remotePath: String,
        sha512: String? = nil,
        size: Int64 = 100
    ) -> ExistingRemoteFile {
        ExistingRemoteFile(
            remotePath: remotePath,
            filename: (remotePath as NSString).lastPathComponent,
            size: size,
            sha512: sha512
        )
    }

    // MARK: - New file (no existing equivalent)

    func testClassifiesAsNewWhenNoExisting() {
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/sodium-0.5.8.jar")],
            existing: [],
            rootPath: "/srv"
        )
        XCTAssertEqual(plan.decisions.count, 1)
        XCTAssertEqual(plan.decisions[0].classification, .new)
        XCTAssertTrue(plan.backupTargets.isEmpty)
    }

    // MARK: - Already installed

    func testClassifiesAsAlreadyInstalledWhenHashMatches() {
        let hash = "c" + String(repeating: "b", count: 127)
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/sodium-0.5.8.jar", sha512: hash)],
            existing: [existing(remotePath: "/srv/mods/sodium-0.5.8.jar", sha512: hash)],
            rootPath: "/srv"
        )
        XCTAssertEqual(plan.decisions[0].classification, .alreadyInstalled)
        XCTAssertTrue(plan.backupTargets.isEmpty)
    }

    func testTreatsFilenameMatchAsSkipWhenHashUnknown() {
        // No hash computed on the server side — trust filename identity and
        // skip. Plays well with drop-the-same-pack-twice.
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/sodium-0.5.8.jar")],
            existing: [existing(remotePath: "/srv/mods/sodium-0.5.8.jar", sha512: nil)],
            rootPath: "/srv"
        )
        XCTAssertEqual(plan.decisions[0].classification, .alreadyInstalled)
    }

    // MARK: - Replacement by prefix (version upgrade)

    func testReplacesOlderVersionByFilenamePrefix() {
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/sodium-fabric-0.5.8.jar")],
            existing: [existing(remotePath: "/srv/mods/sodium-fabric-0.5.7.jar")],
            rootPath: "/srv"
        )
        guard case .replacingExistingVersion(let oldPath, let oldFilename) = plan.decisions[0].classification else {
            return XCTFail("Expected replacingExistingVersion")
        }
        XCTAssertEqual(oldPath, "/srv/mods/sodium-fabric-0.5.7.jar")
        XCTAssertEqual(oldFilename, "sodium-fabric-0.5.7.jar")
        XCTAssertEqual(plan.backupTargets.map(\.remotePath), ["/srv/mods/sodium-fabric-0.5.7.jar"])
    }

    func testReplacesSamePathDifferentHash() {
        let incomingHash = "c" + String(repeating: "b", count: 127)
        let existingHash = "d" + String(repeating: "a", count: 127)
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/foo.jar", sha512: incomingHash)],
            existing: [existing(remotePath: "/srv/mods/foo.jar", sha512: existingHash)],
            rootPath: "/srv"
        )
        guard case .replacingExistingVersion = plan.decisions[0].classification else {
            return XCTFail("Expected replacingExistingVersion")
        }
        XCTAssertEqual(plan.backupTargets.count, 1)
    }

    // MARK: - Mixed flow

    func testMixedDecisionsMapCorrectly() {
        let plan = ModUpdatePlanner.plan(
            selected: [
                incoming(path: "mods/sodium-fabric-0.5.8.jar"),
                incoming(path: "mods/iris-1.7.0.jar"),
                incoming(path: "mods/createmod-0.5.0.jar")
            ],
            existing: [
                existing(remotePath: "/srv/mods/sodium-fabric-0.5.7.jar"), // update
                existing(remotePath: "/srv/mods/iris-1.7.0.jar"),           // skip (same filename)
                // createmod has no existing equivalent → new
            ],
            rootPath: "/srv"
        )
        let byPath = Dictionary(uniqueKeysWithValues: plan.decisions.map { ($0.incoming.path, $0.classification) })
        if case .replacingExistingVersion = byPath["mods/sodium-fabric-0.5.8.jar"] {} else {
            XCTFail("sodium should be update")
        }
        XCTAssertEqual(byPath["mods/iris-1.7.0.jar"], .alreadyInstalled)
        XCTAssertEqual(byPath["mods/createmod-0.5.0.jar"], .new)
        XCTAssertEqual(plan.backupTargets.count, 1, "Only sodium's old jar gets backed up")
    }

    // MARK: - Scope

    func testDifferentDirectoryIsNotAPrefixMatch() {
        // Incoming is in mods/; existing same-prefix jar lives in a different
        // folder → no replacement. Prevents cross-folder collision.
        let plan = ModUpdatePlanner.plan(
            selected: [incoming(path: "mods/sodium-0.5.8.jar")],
            existing: [existing(remotePath: "/srv/backup/sodium-0.5.7.jar")],
            rootPath: "/srv"
        )
        XCTAssertEqual(plan.decisions[0].classification, .new)
        XCTAssertTrue(plan.backupTargets.isEmpty)
    }

    func testDoesNotDoubleCountExistingJarAcrossTwoIncoming() {
        // Two incoming jars with the same prefix — only the first should
        // claim the existing "old" jar. Second becomes .new.
        let plan = ModUpdatePlanner.plan(
            selected: [
                incoming(path: "mods/multi-0.2.0.jar"),
                incoming(path: "mods/multi-0.3.0.jar")
            ],
            existing: [existing(remotePath: "/srv/mods/multi-0.1.0.jar")],
            rootPath: "/srv"
        )
        let replacing = plan.decisions.filter {
            if case .replacingExistingVersion = $0.classification { return true }
            return false
        }
        XCTAssertEqual(replacing.count, 1)
        XCTAssertEqual(plan.backupTargets.count, 1)
    }
}
