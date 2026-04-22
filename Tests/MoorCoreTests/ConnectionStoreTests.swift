import XCTest
@testable import MoorCore

final class ConnectionStoreTests: XCTestCase {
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

    func testEmptyWhenNothingSaved() throws {
        let store = ConnectionStore(defaults: defaults)
        XCTAssertEqual(try store.load(), [])
    }

    func testRoundTrip() throws {
        let store = ConnectionStore(defaults: defaults)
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
        let store = ConnectionStore(defaults: defaults)
        let a = ServerConnection(nickname: "A", networkProtocol: .sftp, host: "a", username: "u",
                                 authentication: .password(keychainReference: "r"))
        let b = ServerConnection(nickname: "B", networkProtocol: .sftp, host: "b", username: "u",
                                 authentication: .password(keychainReference: "r"))
        try store.save([a])
        try store.save([b])
        XCTAssertEqual(try store.load().map(\.nickname), ["B"])
    }
}
