import XCTest
@testable import MoorCore

final class PersistentConnectionManagerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "moor.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeManager() -> PersistentConnectionManager {
        let store = ConnectionStore(defaults: defaults)
        // Use a test-only keychain namespace so we don't collide with real credentials.
        let vault = CredentialVault(keychain: KeychainStore(service: "co.later.Moor.tests.\(UUID().uuidString)", accessGroup: nil))
        return PersistentConnectionManager(store: store, vault: vault)
    }

    func testAddListUpdateRemove() async throws {
        let manager = makeManager()
        let c1 = ServerConnection(nickname: "Beta", networkProtocol: .sftp, host: "b.example.com", username: "u",
                                  authentication: .password(keychainReference: "r"))
        let c2 = ServerConnection(nickname: "Alpha", networkProtocol: .sftp, host: "a.example.com", username: "u",
                                  authentication: .password(keychainReference: "r"))
        try await manager.add(c1)
        try await manager.add(c2)

        // Sorted alphabetically by nickname.
        let list = await manager.list()
        XCTAssertEqual(list.map(\.nickname), ["Alpha", "Beta"])

        var updated = c1
        updated.nickname = "Zeta"
        try await manager.update(updated)
        let afterUpdate = await manager.list().map(\.nickname)
        XCTAssertEqual(afterUpdate, ["Alpha", "Zeta"])

        try await manager.remove(id: c2.id)
        let afterRemove = await manager.list().map(\.nickname)
        XCTAssertEqual(afterRemove, ["Zeta"])
    }

    func testPersistsAcrossManagerInstances() async throws {
        let first = makeManager()
        let c = ServerConnection(nickname: "Keep", networkProtocol: .sftp, host: "h", username: "u",
                                 authentication: .password(keychainReference: "r"))
        try await first.add(c)

        let second = PersistentConnectionManager(store: ConnectionStore(defaults: defaults))
        let list = await second.list()
        XCTAssertEqual(list.map(\.nickname), ["Keep"])
    }
}
