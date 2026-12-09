import XCTest
@testable import MoorCore

final class TemporaryCleanupTests: XCTestCase {
    private let since = Date(timeIntervalSince1970: 1_800_000_000)

    func testTargetName() {
        XCTAssertEqual(RemoteTempNaming.targetName(of: ".a.txt.moor-upload-1a2b3c4d"), "a.txt")
        XCTAssertEqual(RemoteTempNaming.targetName(of: RemoteTempNaming.temporaryName(for: "x.moor-upload-y")), "x.moor-upload-y")
        XCTAssertNil(RemoteTempNaming.targetName(of: "a.txt"))
        XCTAssertNil(RemoteTempNaming.targetName(of: ".a.txt.moor-upload-zzzz"), "not our token")
        XCTAssertNil(RemoteTempNaming.targetName(of: "..moor-upload-1a2b3c4d"))
    }

    private func run(
        _ cleanup: PendingTemporaryCleanup, files: [String: Int64], failing: RemoteError? = nil
    ) async -> (TemporaryCleanup.Outcome, removed: [String]) {
        var removed: [String] = []
        let outcome = await TemporaryCleanup.run(
            cleanup,
            stat: { path in
                if let failing { throw failing }
                guard let size = files[path] else { throw RemoteError.notFound(path: path) }
                return RemoteItem(path: path, name: RemotePath.filename(of: path), kind: .file, size: size, modifiedAt: nil, permissions: nil)
            },
            remove: { removed.append($0) })
        return (outcome, removed)
    }

    func testRemovedWhenItsFileIsThere() async {
        let cleanup = PendingTemporaryCleanup(path: "/.f.moor-upload-1a2b3c4d", target: "/f", completeSize: 10, since: since)
        let result = await run(cleanup, files: ["/f": 10, cleanup.path: 10])
        XCTAssertEqual(result.0, .done)
        XCTAssertEqual(result.removed, [cleanup.path])
    }

    func testKeptWhenItIsTheOnlyCompleteCopy() async {
        let cleanup = PendingTemporaryCleanup(path: "/.f.moor-upload-1a2b3c4d", target: "/f", completeSize: 10, since: since)
        let result = await run(cleanup, files: [cleanup.path: 10])
        XCTAssertEqual(result.0, .done)
        XCTAssertEqual(result.removed, [])
    }

    func testAPartialCopyGoesEvenWithoutItsFile() async {
        let cleanup = PendingTemporaryCleanup(path: "/.f.moor-upload-1a2b3c4d", target: "/f", completeSize: 10, since: since)
        let result = await run(cleanup, files: [cleanup.path: 4])
        XCTAssertEqual(result.removed, [cleanup.path])
    }

    func testRetriedWhileTheServerIsDown() async {
        let cleanup = PendingTemporaryCleanup(path: "/.f.moor-upload-1a2b3c4d", target: "/f", completeSize: nil, since: since)
        let result = await run(cleanup, files: [:], failing: .unreachable("down"))
        XCTAssertEqual(result.0, .retryLater)
        let refused = await run(cleanup, files: [:], failing: .permissionDenied(path: "/f"))
        XCTAssertEqual(refused.0, .done, "a refusal won't change by retrying")
    }

    func testMergedDedupesAndCaps() {
        let a = PendingTemporaryCleanup(path: "/a", target: "/x", completeSize: nil, since: since)
        let many = (0..<(TemporaryCleanup.maxPending + 5)).map {
            PendingTemporaryCleanup(path: "/p\($0)", target: "/x", completeSize: nil, since: since.addingTimeInterval(Double($0)))
        }
        XCTAssertEqual(TemporaryCleanup.merged([a], [a]).count, 1)
        let capped = TemporaryCleanup.merged([], many)
        XCTAssertEqual(capped.count, TemporaryCleanup.maxPending)
        XCTAssertEqual(capped.last?.path, many.last?.path, "keeps the newest")
    }

    func testPendingCleanupsAreSavedPerServer() throws {
        let suite = "moor.cleanup.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        let cleanup = PendingTemporaryCleanup(path: "/a", target: "/x", completeSize: 3, since: since)
        SyncSharedState.setPendingCleanups([cleanup], for: id, defaults: defaults)
        XCTAssertEqual(SyncSharedState.pendingCleanups(for: id, defaults: defaults), [cleanup])
        XCTAssertEqual(SyncSharedState.pendingCleanups(for: UUID(), defaults: defaults), [])
        SyncSharedState.clear(serverID: id, defaults: defaults)
        XCTAssertEqual(SyncSharedState.pendingCleanups(for: id, defaults: defaults), [])
    }
}
