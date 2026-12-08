import XCTest
@testable import MoorCore

final class PersistentConnectionManagerTests: XCTestCase {
    private var service: String!

    override func setUp() {
        super.setUp()
        service = "io.moor.Moor.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        // Each test uses a throwaway Keychain service; don't leave it behind.
        try? KeychainStore(service: service, accessGroup: nil).removeAllItems()
        super.tearDown()
    }

    private func makeManager() -> PersistentConnectionManager {
        let keychain = KeychainStore(service: service, accessGroup: nil)
        return PersistentConnectionManager(
            store: ConnectionStore(keychain: keychain),
            vault: CredentialVault(keychain: keychain)
        )
    }

    func testAddListUpdateRemove() async throws {
        let manager = makeManager()
        let c1 = ServerConnection(nickname: "Beta", networkProtocol: .sftp, host: "b.example.com", username: "u",
                                  authentication: .password(keychainReference: "r"))
        let c2 = ServerConnection(nickname: "Alpha", networkProtocol: .sftp, host: "a.example.com", username: "u",
                                  authentication: .password(keychainReference: "r"))
        try await manager.add(c1)
        try await manager.add(c2)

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

        let keychain = KeychainStore(service: service, accessGroup: nil)
        let second = PersistentConnectionManager(
            store: ConnectionStore(keychain: keychain),
            vault: CredentialVault(keychain: keychain)
        )
        let list = await second.list()
        XCTAssertEqual(list.map(\.nickname), ["Keep"])
    }
}
