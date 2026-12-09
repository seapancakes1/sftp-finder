import XCTest
@testable import MoorCore

final class FinderLockPlannerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func beat(aliveAgo: TimeInterval?, locks: [String]? = nil, watched: Int = 3) -> SyncSharedState.Heartbeat {
        SyncSharedState.Heartbeat(
            aliveAt: aliveAgo.map { now.addingTimeInterval(-$0) } ?? .distantPast,
            watchedFolders: watched,
            nextScanAt: now.addingTimeInterval(-30),
            lockTargets: locks
        )
    }

    private func targets(_ beat: SyncSharedState.Heartbeat?, wakingFor: TimeInterval? = nil) -> [String] {
        FinderLockPlanner.targets(heartbeat: beat, wakingSince: wakingFor.map { now.addingTimeInterval(-$0) }, at: now, staleAfter: 20)
    }

    func testNoExtensionYetLocksNothing() {
        XCTAssertEqual(targets(nil, wakingFor: 10_000), [])
    }

    func testARunningExtensionsTargetsAreUsed() {
        XCTAssertEqual(targets(beat(aliveAgo: 3, locks: ["s:A", "i:7"])), ["s:A", "i:7"])
        XCTAssertEqual(targets(beat(aliveAgo: 3)), [], "older builds publish none")
    }

    func testAnEndedExtensionsLastTargetsStillCount() {
        XCTAssertEqual(targets(beat(aliveAgo: nil, locks: ["s:A"]), wakingFor: 30), ["s:A"])
    }

    func testAnExtensionThatWontWakeLocksEverything() {
        let ended = beat(aliveAgo: nil, locks: [])
        XCTAssertEqual(targets(ended, wakingFor: FinderLockPlanner.deadAfter - 1), [])
        XCTAssertEqual(targets(ended, wakingFor: FinderLockPlanner.deadAfter), [FinderLockPlanner.wholeDomain])
        let silent = beat(aliveAgo: 60, locks: [])
        XCTAssertEqual(targets(silent, wakingFor: FinderLockPlanner.deadAfter), [FinderLockPlanner.wholeDomain])
    }

    func testARunningExtensionIsNeverTreatedAsDead() {
        XCTAssertEqual(targets(beat(aliveAgo: 3), wakingFor: 10_000), [])
    }

    func testRunningSinceCarriesOverQuickRelaunchesOnly() {
        let start = now.addingTimeInterval(-3600)
        let beat = SyncSharedState.Heartbeat(aliveAt: .distantPast, watchedFolders: 1, runningSince: start,
                                             writtenAt: now.addingTimeInterval(-30))
        XCTAssertEqual(beat.runningSince(forProcessStartingAt: now), start, "relaunched 30 s after the last beat")
        let later = now.addingTimeInterval(SyncSharedState.Heartbeat.continuityWindow)
        XCTAssertEqual(beat.runningSince(forProcessStartingAt: later), later, "after a gap (sleep), start over")
        let old = SyncSharedState.Heartbeat(aliveAt: now, watchedFolders: 1)
        XCTAssertEqual(old.runningSince(forProcessStartingAt: now), now, "older builds carry nothing")
    }

    func testHeartbeatCarriesLockTargets() throws {
        let suite = "moor.lock.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SyncSharedState.publishHeartbeat(domainID: "d", watchedFolders: 1, lockTargets: ["s:A"], at: now, defaults: defaults)
        XCTAssertEqual(SyncSharedState.heartbeat(domainID: "d", defaults: defaults)?.lockTargets, ["s:A"])
    }
}
