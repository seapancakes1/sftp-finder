import XCTest
@testable import MoorCore

final class SyncSharedStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "moor.sync.shared.tests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testSignInRejectionRoundTripsAndIsCleared() throws {
        let id = UUID()
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(SyncSharedState.SignInRejection(.unreachable("down"), at: at, settingsFingerprint: "f"))
        let password = try XCTUnwrap(SyncSharedState.SignInRejection(.authenticationFailed("bad"), at: at, settingsFingerprint: "f"))
        SyncSharedState.recordSignInRejection(password, for: id, defaults: defaults)
        XCTAssertEqual(SyncSharedState.signInRejection(for: id, defaults: defaults), password)
        XCTAssertEqual(password.error, .authenticationFailed("bad"))

        let hostKey = try XCTUnwrap(SyncSharedState.SignInRejection(.hostKeyMismatch(expected: "a", actual: "b"), at: at, settingsFingerprint: "f"))
        SyncSharedState.recordSignInRejection(hostKey, for: id, defaults: defaults)
        XCTAssertEqual(SyncSharedState.signInRejection(for: id, defaults: defaults)?.error, .hostKeyMismatch(expected: "a", actual: "b"))

        SyncSharedState.clear(serverID: id, defaults: defaults)
        XCTAssertNil(SyncSharedState.signInRejection(for: id, defaults: defaults))
    }

    func testHeartbeatRoundTripsPerDomain() {
        XCTAssertNil(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults))
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        SyncSharedState.publishHeartbeat(domainID: "moor-root", watchedFolders: 3, at: at, writtenAt: at, defaults: defaults)
        SyncSharedState.publishHeartbeat(domainID: "moor-server-x", watchedFolders: 0, at: at, defaults: defaults)
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults),
                       .init(aliveAt: at, watchedFolders: 3, writtenAt: at))
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "moor-server-x", defaults: defaults)?.watchedFolders, 0)
    }

    func testHeartbeatCarriesTheNextPoll() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let next = at.addingTimeInterval(45)
        SyncSharedState.publishHeartbeat(domainID: "moor-root", watchedFolders: 2, nextScanAt: next, at: at, defaults: defaults)
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults)?.nextScanAt, next)
    }

    func testHeartbeatsFromOlderBuildsStillDecode() throws {
        let old = #"{"aliveAt":700000000,"watchedFolders":1}"#
        defaults.set(Data(old.utf8), forKey: "moor.sync.heartbeat.moor-root")
        let beat = try XCTUnwrap(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults))
        XCTAssertNil(beat.nextScanAt)
        XCTAssertTrue(beat.needsWake(at: beat.aliveAt.addingTimeInterval(60), staleAfter: 20), "no due date counts as due")
    }

    func testWakeOnlyWhenEndedOrSilentAndAPollIsDue() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        typealias Beat = SyncSharedState.Heartbeat
        // Running (recent beat): never.
        XCTAssertFalse(Beat(aliveAt: t, watchedFolders: 1, nextScanAt: t).needsWake(at: t.addingTimeInterval(10), staleAfter: 20))
        // Ended, poll due: wake.
        XCTAssertTrue(Beat(aliveAt: .distantPast, watchedFolders: 1, nextScanAt: t).needsWake(at: t, staleAfter: 20))
        // Ended, poll not due yet: wait.
        XCTAssertFalse(Beat(aliveAt: .distantPast, watchedFolders: 1, nextScanAt: t.addingTimeInterval(30)).needsWake(at: t, staleAfter: 20))
        // Killed without saying so (silent), poll due: wake.
        XCTAssertTrue(Beat(aliveAt: t, watchedFolders: 1, nextScanAt: t).needsWake(at: t.addingTimeInterval(21), staleAfter: 20))
        // Nothing to watch: never.
        XCTAssertFalse(Beat(aliveAt: .distantPast, watchedFolders: 0, nextScanAt: t).needsWake(at: t, staleAfter: 20))
    }

    func testRescanRequestsMergeWithinTwoMinutes() {
        let server = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        SyncSharedState.requestRescan(serverID: server, path: "/a", at: start, defaults: defaults)
        SyncSharedState.requestRescan(serverID: server, path: "/b", at: start.addingTimeInterval(30), defaults: defaults)
        XCTAssertEqual(SyncSharedState.rescanRequest(for: server, defaults: defaults)?.paths, ["/a", "/b"])
        SyncSharedState.requestRescan(serverID: server, path: nil, at: start.addingTimeInterval(40), defaults: defaults)
        XCTAssertEqual(SyncSharedState.rescanRequest(for: server, defaults: defaults)?.paths, [], "whole-server absorbs paths")
        SyncSharedState.requestRescan(serverID: server, path: "/c", at: start.addingTimeInterval(500), defaults: defaults)
        XCTAssertEqual(SyncSharedState.rescanRequest(for: server, defaults: defaults)?.paths, ["/c"])
    }
}
