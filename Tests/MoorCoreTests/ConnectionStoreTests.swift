import XCTest
@testable import MoorCore

final class ConnectionStoreTests: XCTestCase {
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

    private func makeStore() -> ConnectionStore {
        ConnectionStore(keychain: KeychainStore(service: service, accessGroup: nil))
    }

    func testEmptyWhenNothingSaved() throws {
        XCTAssertEqual(try makeStore().load(), [])
    }

    func testRoundTrip() throws {
        let store = makeStore()
        let connection = ServerConnection(
            nickname: "Prod",
            networkProtocol: .sftp,
            host: "prod.example.com",
            port: 2222,
            username: "deploy",
            authentication: .password(keychainReference: "ref-1"),
            defaultRemotePath: "/srv/www"
        )
        try store.save([connection])
        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.host, "prod.example.com")
        XCTAssertEqual(loaded.first?.port, 2222)
        XCTAssertEqual(loaded.first?.defaultRemotePath, "/srv/www")
    }

    func testOverwriteReplacesList() throws {
        let store = makeStore()
        let a = ServerConnection(nickname: "A", networkProtocol: .sftp, host: "a", username: "u",
                                 authentication: .password(keychainReference: "r"))
        let b = ServerConnection(nickname: "B", networkProtocol: .sftp, host: "b", username: "u",
                                 authentication: .password(keychainReference: "r"))
        try store.save([a])
        try store.save([b])
        XCTAssertEqual(try store.load().map(\.nickname), ["B"])
    }

    func testSecondStoreInstanceSeesFirstsWrite() throws {
        // The cross-process contract: both app and extension see the same data.
        let a = makeStore()
        let connection = ServerConnection(nickname: "Shared", networkProtocol: .sftp, host: "h", username: "u",
                                          authentication: .password(keychainReference: "r"))
        try a.save([connection])

        let b = ConnectionStore(keychain: KeychainStore(service: service, accessGroup: nil))
        XCTAssertEqual(try b.load().map(\.nickname), ["Shared"])
    }
}
