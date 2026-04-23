import XCTest
@testable import MoorCore

final class ProtectedPathRegistryTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "moor.protected.paths.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func samplePaths(connectionID: UUID) -> [ProtectedPath] {
        [
            ProtectedPath(
                connectionID: connectionID,
                pluginID: "co.later.moor.minecraft",
                path: "/mc/world",
                humanName: "World",
                reason: "All player state.",
                requiresTypedConfirmation: true
            ),
            ProtectedPath(
                connectionID: connectionID,
                pluginID: "co.later.moor.minecraft",
                path: "/mc/config",
                humanName: "Config",
                reason: "Mod configs.",
                requiresTypedConfirmation: false
            )
        ]
    }

    func testWriteThenReadReturnsSamePaths() {
        let registry = ProtectedPathRegistry(defaults: defaults)
        let id = UUID()
        let paths = samplePaths(connectionID: id)
        registry.setProtectedPaths(paths, connectionID: id)
        XCTAssertEqual(registry.protectedPaths(connectionID: id), paths)
    }

    func testMissingConnectionReturnsEmpty() {
        let registry = ProtectedPathRegistry(defaults: defaults)
        XCTAssertTrue(registry.protectedPaths(connectionID: UUID()).isEmpty)
    }

    func testClearRemovesEntriesForConnection() {
        let registry = ProtectedPathRegistry(defaults: defaults)
        let id = UUID()
        registry.setProtectedPaths(samplePaths(connectionID: id), connectionID: id)
        registry.clear(connectionID: id)
        XCTAssertTrue(registry.protectedPaths(connectionID: id).isEmpty)
    }

    func testIndependentConnections() {
        let registry = ProtectedPathRegistry(defaults: defaults)
        let a = UUID()
        let b = UUID()
        registry.setProtectedPaths(samplePaths(connectionID: a), connectionID: a)
        XCTAssertFalse(registry.protectedPaths(connectionID: a).isEmpty)
        XCTAssertTrue(registry.protectedPaths(connectionID: b).isEmpty)
    }
}
