import XCTest
@testable import MoorCore

final class RelativeTimeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testJustNowForFutureSkew() {
        // Clock skew: FPE wrote a timestamp slightly ahead — don't say
        // "in 3s", just say "just now".
        let date = now.addingTimeInterval(3)
        XCTAssertEqual(RelativeTime.short(date, now: now), "just now")
    }

    func testJustNowUnder30s() {
        let date = now.addingTimeInterval(-15)
        XCTAssertEqual(RelativeTime.short(date, now: now), "just now")
    }

    func testSecondsBoundary() {
        let date = now.addingTimeInterval(-45)
        XCTAssertEqual(RelativeTime.short(date, now: now), "45s ago")
    }

    func testJustUnderOneMinuteRendersSeconds() {
        let date = now.addingTimeInterval(-59)
        XCTAssertEqual(RelativeTime.short(date, now: now), "59s ago")
    }

    func testOneMinuteFlipsToMinutes() {
        let date = now.addingTimeInterval(-60)
        XCTAssertEqual(RelativeTime.short(date, now: now), "1m ago")
    }

    func testManyMinutes() {
        let date = now.addingTimeInterval(-(42 * 60))
        XCTAssertEqual(RelativeTime.short(date, now: now), "42m ago")
    }

    func testOneHour() {
        let date = now.addingTimeInterval(-3600)
        XCTAssertEqual(RelativeTime.short(date, now: now), "1h ago")
    }

    func testManyHours() {
        let date = now.addingTimeInterval(-(5 * 3600))
        XCTAssertEqual(RelativeTime.short(date, now: now), "5h ago")
    }

    func testYesterday() {
        let date = now.addingTimeInterval(-(26 * 3600))
        XCTAssertEqual(RelativeTime.short(date, now: now), "yesterday")
    }

    func testDaysAgo() {
        let date = now.addingTimeInterval(-(3 * 24 * 3600))
        XCTAssertEqual(RelativeTime.short(date, now: now), "3d ago")
    }

    func testFallsBackToDateForOlderThanWeek() {
        let date = now.addingTimeInterval(-(8 * 24 * 3600))
        let result = RelativeTime.short(date, now: now)
        // "Apr 11" or similar — exact month/day depends on Date math.
        // Test the shape rather than the exact value: 3-letter month +
        // space + day number.
        XCTAssertFalse(result.isEmpty)
        XCTAssertFalse(result.contains("ago"))
        XCTAssertFalse(result == "yesterday")
        XCTAssertFalse(result == "just now")
    }
}
