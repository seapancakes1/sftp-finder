import XCTest
@testable import MoorCore

final class NotificationPreferencesTests: XCTestCase {
    func testDefaultsMatchSpec() {
        let defaults = NotificationPreferences.default
        XCTAssertFalse(defaults.connectionEstablished, "Connection established should default off per spec")
        XCTAssertTrue(defaults.connectionLost)
        XCTAssertTrue(defaults.uploadFailed)
        XCTAssertTrue(defaults.largeTransferComplete)
    }

    func testStoreRoundTrip() {
        let suiteName = "moor.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = NotificationPreferencesStore(defaults: { defaults })
        XCTAssertEqual(store.load(), .default, "Empty defaults should yield spec defaults")

        var custom = NotificationPreferences.default
        custom.connectionEstablished = true
        custom.largeTransferComplete = false
        store.save(custom)

        XCTAssertEqual(store.load(), custom)
    }
}
