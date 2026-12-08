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

    func testHeartbeatRoundTripsPerDomain() {
        XCTAssertNil(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults))
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        SyncSharedState.publishHeartbeat(domainID: "moor-root", watchedFolders: 3, at: at, defaults: defaults)
        SyncSharedState.publishHeartbeat(domainID: "moor-server-x", watchedFolders: 0, at: at, defaults: defaults)
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "moor-root", defaults: defaults),
                       .init(aliveAt: at, watchedFolders: 3))
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "moor-server-x", defaults: defaults)?.watchedFolders, 0)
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
