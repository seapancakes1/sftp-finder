import XCTest
@testable import MoorCore

final class ServerAlertsTests: XCTestCase {
    private let id = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func server(_ health: ServerSyncStatus.Health, since: Date) -> ServerAlerts.Server {
        ServerAlerts.Server(id: id, name: "Survival", host: "mc.example.com",
                            status: ServerSyncStatus(health: health, updatedAt: since))
    }

    func test_offlineWaitsBeforeNotifyingAndNotifiesOnce() {
        var record = ServerAlerts.Record()
        var result = ServerAlerts.evaluate([server(.offline, since: start)], record: record, now: start.addingTimeInterval(30))
        XCTAssertEqual(result.alerts, [], "a short outage stays quiet")
        record = result.record

        result = ServerAlerts.evaluate([server(.offline, since: start)], record: record, now: start.addingTimeInterval(121))
        XCTAssertEqual(result.alerts.map(\.kind), [.offline])
        XCTAssertEqual(result.alerts.first?.title, "Survival is offline")
        XCTAssertTrue(result.alerts.first?.body.contains("mc.example.com") ?? false)
        record = result.record

        result = ServerAlerts.evaluate([server(.offline, since: start)], record: record, now: start.addingTimeInterval(600))
        XCTAssertEqual(result.alerts, [], "once per outage")
    }

    func test_backOnlineOnlyAfterAnAnnouncedOutage() {
        let quiet = ServerAlerts.evaluate([server(.connected, since: start)], record: ServerAlerts.Record(), now: start)
        XCTAssertEqual(quiet.alerts, [])

        let down = ServerAlerts.evaluate([server(.offline, since: start)], record: ServerAlerts.Record(),
                                         now: start.addingTimeInterval(200))
        let up = ServerAlerts.evaluate([server(.connected, since: start.addingTimeInterval(300))], record: down.record,
                                       now: start.addingTimeInterval(300))
        XCTAssertEqual(up.alerts.map(\.kind), [.backOnline])
        XCTAssertEqual(up.record.announced, [:])

        let blip = ServerAlerts.evaluate([server(.offline, since: start.addingTimeInterval(305))], record: up.record,
                                         now: start.addingTimeInterval(310))
        let blipOver = ServerAlerts.evaluate([server(.connected, since: start)], record: blip.record,
                                             now: start.addingTimeInterval(320))
        XCTAssertEqual(blip.alerts + blipOver.alerts, [], "an outage nobody was told about ends quietly")
    }

    func test_signInIsImmediateAndRecoveryIsQuiet() {
        let needed = ServerAlerts.evaluate([server(.signInProblem, since: start)], record: ServerAlerts.Record(), now: start)
        XCTAssertEqual(needed.alerts.map(\.kind), [.signIn])
        let again = ServerAlerts.evaluate([server(.signInProblem, since: start)], record: needed.record,
                                          now: start.addingTimeInterval(60))
        XCTAssertEqual(again.alerts, [])
        let fixed = ServerAlerts.evaluate([server(.connected, since: start)], record: again.record,
                                          now: start.addingTimeInterval(90))
        XCTAssertEqual(fixed.alerts, [], "the user just signed in; no need to say so")
        XCTAssertEqual(fixed.record.announced, [:])
    }

    func test_removedServersAreForgotten() {
        var record = ServerAlerts.Record()
        record.announced[UUID()] = .offline
        let result = ServerAlerts.evaluate([server(.connected, since: start)], record: record, now: start)
        XCTAssertEqual(result.record.announced, [:])
    }

    func test_recordRoundTrips() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ServerAlertsTests-\(UUID().uuidString)"))
        var record = ServerAlerts.Record()
        record.announced[id] = .signIn
        ServerAlerts.saveRecord(record, defaults: defaults)
        XCTAssertEqual(ServerAlerts.loadRecord(defaults: defaults), record)
    }
}
