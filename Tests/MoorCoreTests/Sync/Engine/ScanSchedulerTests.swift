import XCTest
@testable import MoorCore

final class ScanSchedulerTests: XCTestCase {
    private let server = UUID()
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func due(_ s: ScanScheduler, at offset: TimeInterval) -> [Int64] {
        s.dueScans(at: t0.addingTimeInterval(offset), maxPerServer: 10)[server] ?? []
    }

    private func overdue(_ s: ScanScheduler, at offset: TimeInterval, notBefore: TimeInterval = 0) -> [Int64] {
        s.overdueRowIDs(at: t0.addingTimeInterval(offset), notBefore: t0.addingTimeInterval(notBefore), grace: 60)
    }

    func test_coldFolderIsOverdueOnlyWellPastItsPoll() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        s.recordScan(rowID: 1, at: t0, changed: false) // cold: every 300 s
        XCTAssertEqual(overdue(s, at: 600), [], "due at 300, late by max(60, 300) only after 600")
        XCTAssertEqual(overdue(s, at: 601), [1])
    }

    func test_hotFolderIsOverdueAMinutePastItsPoll() {
        var s = ScanScheduler()
        s.noteActivity(rowID: 1, serverID: server, at: t0)
        s.recordScan(rowID: 1, at: t0, changed: false) // hot, streak 1: 6 s
        XCTAssertEqual(overdue(s, at: 66), [])
        XCTAssertEqual(overdue(s, at: 67), [1])
    }

    func test_failedScansDontCountAsListings() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        s.recordScan(rowID: 1, at: t0, changed: false)
        s.recordFailedScan(rowID: 1, at: t0.addingTimeInterval(500))
        XCTAssertEqual(overdue(s, at: 601), [1])
        s.recordScan(rowID: 1, at: t0.addingTimeInterval(602), changed: false)
        XCTAssertEqual(overdue(s, at: 602), [])
    }

    func test_neverListedFoldersAreNotOverdue() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        s.track(rowID: 2, serverID: server, scannedAt: .distantPast)
        XCTAssertEqual(overdue(s, at: 10_000), [])
    }

    func test_restoredFoldersGetAChanceBeforeTheyCountAsOverdue() {
        var s = ScanScheduler()
        // Listed hours before this process started.
        s.track(rowID: 1, serverID: server, scannedAt: t0.addingTimeInterval(-3 * 3600), activeAt: nil)
        XCTAssertEqual(overdue(s, at: 10, notBefore: 0), [])
        XCTAssertEqual(overdue(s, at: 300, notBefore: 0), [])
        XCTAssertEqual(overdue(s, at: 301, notBefore: 0), [1], "the restored poll had max(60, 300) s to happen")
    }

    func test_neverScannedIsDueImmediately() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        XCTAssertEqual(due(s, at: 0), [1])
    }

    func test_hotFolderBacksOffWhileUnchanged() {
        var s = ScanScheduler()
        s.noteActivity(rowID: 1, serverID: server, at: t0)
        s.recordScan(rowID: 1, at: t0, changed: false) // streak 1 → 6 s
        XCTAssertEqual(due(s, at: 5), [])
        XCTAssertEqual(due(s, at: 6), [1])
        s.recordScan(rowID: 1, at: t0.addingTimeInterval(6), changed: false) // streak 2 → 9 s
        XCTAssertEqual(due(s, at: 14), [])
        XCTAssertEqual(due(s, at: 15), [1])
        // A change resets the backoff to the base interval.
        s.recordScan(rowID: 1, at: t0.addingTimeInterval(15), changed: true)
        XCTAssertEqual(due(s, at: 19), [1])
    }

    func test_hotIntervalIsCapped() {
        var s = ScanScheduler()
        s.noteActivity(rowID: 1, serverID: server, at: t0)
        for _ in 0..<20 { s.recordScan(rowID: 1, at: t0, changed: false) }
        XCTAssertEqual(due(s, at: 19), [])
        XCTAssertEqual(due(s, at: 20), [1])
    }

    func test_warmAndColdIntervals() {
        var s = ScanScheduler()
        s.noteActivity(rowID: 1, serverID: server, at: t0)
        // Five minutes later the folder is warm: 45 s.
        let warmScan: TimeInterval = 300
        s.recordScan(rowID: 1, at: t0.addingTimeInterval(warmScan), changed: false)
        XCTAssertEqual(due(s, at: warmScan + 44), [])
        XCTAssertEqual(due(s, at: warmScan + 45), [1])
        // An hour later it's cold: 5 min.
        let coldScan: TimeInterval = 3_600
        s.recordScan(rowID: 1, at: t0.addingTimeInterval(coldScan), changed: false)
        XCTAssertEqual(due(s, at: coldScan + 299), [])
        XCTAssertEqual(due(s, at: coldScan + 300), [1])
    }

    func test_restoredActivityKeepsTheTier() {
        var s = ScanScheduler()
        // Listed 10 s ago, used 20 s ago: hot, 4 s base interval, overdue.
        s.track(rowID: 1, serverID: server, scannedAt: t0.addingTimeInterval(-10), activeAt: t0.addingTimeInterval(-20))
        XCTAssertEqual(due(s, at: 0), [1])
        // Listed 10 s ago, used 10 min ago: warm, 45 s.
        s.track(rowID: 2, serverID: server, scannedAt: t0.addingTimeInterval(-10), activeAt: t0.addingTimeInterval(-600))
        XCTAssertEqual(due(s, at: 34), [1])
        XCTAssertEqual(due(s, at: 35), [1, 2])
        // An older saved activity doesn't replace a newer one.
        s.noteActivity(rowID: 3, serverID: server, at: t0)
        s.track(rowID: 3, serverID: server, scannedAt: t0, activeAt: t0.addingTimeInterval(-3_600))
        XCTAssertTrue(s.hasHotActivity(at: t0.addingTimeInterval(60)))
    }

    func test_aFolderIsHotWhileItsParentIs() {
        var s = ScanScheduler()
        // Parent 1 just used; child 2 last used an hour ago; 3 unrelated.
        s.noteActivity(rowID: 1, serverID: server, at: t0)
        s.track(rowID: 2, serverID: server, scannedAt: t0, activeAt: t0.addingTimeInterval(-3_600))
        s.setParent(1, of: 2)
        s.track(rowID: 3, serverID: server, scannedAt: t0, activeAt: t0.addingTimeInterval(-600))
        s.recordScan(rowID: 1, at: t0, changed: false)
        XCTAssertEqual(Set(due(s, at: 6)), [1, 2], "child polled at the hot rate (6 s after one unchanged scan for 1, 4 s base for 2)")
        // Once the parent cools down, the child goes back to its own tier.
        s.recordScan(rowID: 2, at: t0.addingTimeInterval(200), changed: false)
        XCTAssertFalse(due(s, at: 230).contains(2))
        XCTAssertTrue(due(s, at: 200 + 300).contains(2), "cold again: 5 min")
    }

    func test_nextScanDate() {
        var s = ScanScheduler()
        XCTAssertNil(s.nextScanDate(at: t0))
        s.track(rowID: 1, serverID: server, scannedAt: t0, activeAt: nil) // cold: 5 min
        XCTAssertEqual(s.nextScanDate(at: t0), t0.addingTimeInterval(300))
        s.track(rowID: 2, serverID: server, scannedAt: t0, activeAt: t0.addingTimeInterval(-600)) // warm: 45 s
        XCTAssertEqual(s.nextScanDate(at: t0), t0.addingTimeInterval(45))
        // Offline: not before the next probe.
        s.recordServerOffline(server, at: t0)
        s.recordServerOffline(server, at: t0)
        s.recordServerOffline(server, at: t0) // 40 s backoff
        XCTAssertEqual(s.nextScanDate(at: t0), t0.addingTimeInterval(45))
        s.track(rowID: 3, serverID: server) // never scanned: due now, but the server is backing off
        XCTAssertEqual(s.nextScanDate(at: t0), t0.addingTimeInterval(40))
    }

    func test_forcedRunsFirstAndImmediately() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server, scannedAt: t0)
        s.track(rowID: 2, serverID: server, scannedAt: t0)
        s.requestImmediate(rowID: 2, serverID: server, at: t0)
        XCTAssertEqual(due(s, at: 0), [2])
    }

    func test_offlineServerOnlyProbesOnBackoff() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        s.track(rowID: 2, serverID: server)
        s.recordServerOffline(server, at: t0) // next probe at +10
        XCTAssertEqual(due(s, at: 5), [])
        XCTAssertEqual(due(s, at: 10).count, 1)
        s.recordServerOffline(server, at: t0.addingTimeInterval(10)) // +20 → 30
        XCTAssertEqual(due(s, at: 29), [])
        XCTAssertEqual(due(s, at: 30).count, 1)
        // A forced refresh probes right away.
        s.requestImmediate(rowID: 2, serverID: server, at: t0.addingTimeInterval(11))
        XCTAssertEqual(due(s, at: 11), [2])
        s.recordServerOnline(server)
        XCTAssertEqual(due(s, at: 11).count, 2)
    }

    func test_busyServersAreSkippedAndPerServerLimitApplies() {
        var s = ScanScheduler()
        for row in 1...6 { s.track(rowID: Int64(row), serverID: server) }
        XCTAssertEqual(s.dueScans(at: t0, maxPerServer: 4)[server]?.count, 4)
        XCTAssertNil(s.dueScans(at: t0, maxPerServer: 4, excluding: [server])[server])
    }

    func test_retainKeepsMaterializedAndRecentlyActive() {
        var s = ScanScheduler()
        s.track(rowID: 1, serverID: server)
        s.track(rowID: 2, serverID: server)
        s.noteActivity(rowID: 3, serverID: server, at: t0)
        s.retain([1], at: t0.addingTimeInterval(60))
        XCTAssertEqual(s.trackedRowIDs, [1, 3])
        s.retain([1], at: t0.addingTimeInterval(600))
        XCTAssertEqual(s.trackedRowIDs, [1])
    }
}
