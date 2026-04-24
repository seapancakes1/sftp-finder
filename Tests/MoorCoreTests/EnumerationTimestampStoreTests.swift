import XCTest
@testable import MoorCore

final class EnumerationTimestampStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "moor.enumeration.timestamp.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testRoundTripRecordAndRead() {
        let store = EnumerationTimestampStore(defaults: defaults)
        let connection = UUID()
        let moment = Date(timeIntervalSince1970: 1_714_000_000)
        store.record(connectionID: connection, at: moment)
        let read = store.lastEnumerated(connectionID: connection)
        XCTAssertNotNil(read)
        XCTAssertEqual(read?.timeIntervalSince1970 ?? 0, moment.timeIntervalSince1970, accuracy: 0.001)
    }

    func testLastEnumeratedReturnsNilWhenNeverRecorded() {
        let store = EnumerationTimestampStore(defaults: defaults)
        XCTAssertNil(store.lastEnumerated(connectionID: UUID()))
    }

    func testClearRemovesOnlyTargetedConnection() {
        let store = EnumerationTimestampStore(defaults: defaults)
        let a = UUID()
        let b = UUID()
        store.record(connectionID: a)
        store.record(connectionID: b)
        store.clear(connectionID: a)
        XCTAssertNil(store.lastEnumerated(connectionID: a))
        XCTAssertNotNil(store.lastEnumerated(connectionID: b))
    }

    func testBucketReturnsNilForMissingTimestamp() {
        XCTAssertNil(EnumerationTimestampStore.bucket(for: nil))
    }

    func testBucketBoundaries() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        // Just under 60s → fresh
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-59), now: now),
            .fresh
        )
        // Exactly 60s → underFive (boundary is exclusive on fresh side)
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-60), now: now),
            .underFive
        )
        // 4m59s → underFive
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-(5 * 60 - 1)), now: now),
            .underFive
        )
        // 5m → underThirty
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-(5 * 60)), now: now),
            .underThirty
        )
        // 29m59s → underThirty
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-(30 * 60 - 1)), now: now),
            .underThirty
        )
        // 30m → overThirty
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-(30 * 60)), now: now),
            .overThirty
        )
        // 2 hours → overThirty
        XCTAssertEqual(
            EnumerationTimestampStore.bucket(for: now.addingTimeInterval(-7200), now: now),
            .overThirty
        )
    }

    func testFreshnessRawValuesAreStable() {
        // The raw values are referenced literally from Info.plist activation
        // predicates — any change requires a matching Info.plist edit.
        XCTAssertEqual(EnumerationTimestampStore.Freshness.fresh.rawValue, "fresh")
        XCTAssertEqual(EnumerationTimestampStore.Freshness.underFive.rawValue, "underFive")
        XCTAssertEqual(EnumerationTimestampStore.Freshness.underThirty.rawValue, "underThirty")
        XCTAssertEqual(EnumerationTimestampStore.Freshness.overThirty.rawValue, "overThirty")
    }
}
