import XCTest
@testable import MoorMinecraft

final class ModUpdateSnapshotTests: XCTestCase {

    func test_freshSnapshotIsNotStale() {
        let snap = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: Date(),
            updatedFiles: [],
            succeeded: true
        )
        XCTAssertFalse(snap.isStale())
    }

    func test_oldSnapshotIsStale() {
        // 24 hours ago > 22-hour threshold → stale.
        let past = Date(timeIntervalSinceNow: -24 * 60 * 60)
        let snap = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: past,
            updatedFiles: [],
            succeeded: true
        )
        XCTAssertTrue(snap.isStale())
    }

    func test_boundaryRespectsThreshold() {
        // Exactly at the threshold: the snapshot should be stale
        // (>= comparison). Pick 22h + 1s to be safe against
        // floating-point noise.
        let past = Date(timeIntervalSinceNow: -(22 * 60 * 60 + 1))
        let snap = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: past,
            updatedFiles: [],
            succeeded: true
        )
        XCTAssertTrue(snap.isStale())
    }

    func test_updateCountDerivesFromFilesArray() {
        let snap = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: Date(),
            updatedFiles: ["/a.jar", "/b.jar", "/c.jar"],
            succeeded: true
        )
        XCTAssertEqual(snap.updateCount, 3)
    }

    func test_codableRoundTrip() throws {
        let original = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedFiles: ["/mods/sodium.jar"],
            succeeded: true,
            errorMessage: nil
        )
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ModUpdateSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, original)
    }

    func test_failedSnapshotStillReportsCount() {
        // A failed check with prior data would normally be replaced
        // wholesale by a new failed snapshot. Confirm the count is
        // still derivable.
        let snap = ModUpdateSnapshot(
            connectionID: UUID(),
            checkedAt: Date(),
            updatedFiles: [],
            succeeded: false,
            errorMessage: "auth failed"
        )
        XCTAssertEqual(snap.updateCount, 0)
        XCTAssertFalse(snap.succeeded)
    }
}
