import XCTest
@testable import MoorCore

@MainActor
final class RestartAdvisoryStoreTests: XCTestCase {
    func test_defaultsToNotSuppressed() {
        let store = RestartAdvisoryStore()
        XCTAssertFalse(store.shouldSuppress(
            connectionID: UUID(),
            operation: .modRemoval
        ))
    }

    func test_markSuppressed_setsFlagForExactPair() {
        let store = RestartAdvisoryStore()
        let conn = UUID()
        store.markSuppressed(connectionID: conn, operation: .modRemoval)
        XCTAssertTrue(store.shouldSuppress(connectionID: conn, operation: .modRemoval))
    }

    func test_suppression_isScopedPerOperation() {
        let store = RestartAdvisoryStore()
        let conn = UUID()
        store.markSuppressed(connectionID: conn, operation: .modRemoval)
        // Different operation on the same connection is still surfaced.
        XCTAssertFalse(store.shouldSuppress(connectionID: conn, operation: .modUpdate))
        XCTAssertFalse(store.shouldSuppress(connectionID: conn, operation: .modpackInstall))
    }

    func test_suppression_isScopedPerConnection() {
        let store = RestartAdvisoryStore()
        let connA = UUID()
        let connB = UUID()
        store.markSuppressed(connectionID: connA, operation: .modRemoval)
        XCTAssertFalse(store.shouldSuppress(
            connectionID: connB,
            operation: .modRemoval
        ))
    }

    func test_reset_clearsAllSuppressions() {
        let store = RestartAdvisoryStore()
        let conn = UUID()
        store.markSuppressed(connectionID: conn, operation: .modUpdate)
        store.markSuppressed(connectionID: conn, operation: .modpackInstall)
        store.reset()
        XCTAssertFalse(store.shouldSuppress(connectionID: conn, operation: .modUpdate))
        XCTAssertFalse(store.shouldSuppress(connectionID: conn, operation: .modpackInstall))
    }

    func test_markSuppressed_isIdempotent() {
        let store = RestartAdvisoryStore()
        let conn = UUID()
        store.markSuppressed(connectionID: conn, operation: .modRemoval)
        store.markSuppressed(connectionID: conn, operation: .modRemoval)
        XCTAssertTrue(store.shouldSuppress(connectionID: conn, operation: .modRemoval))
    }
}
