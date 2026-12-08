import XCTest
@testable import MoorCore

final class KnownHostStoreTests: XCTestCase {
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

    private func makeStore() -> KnownHostStore {
        KnownHostStore(keychain: KeychainStore(service: service, accessGroup: nil))
    }

    func testEmptyByDefault() {
        XCTAssertTrue(makeStore().all().isEmpty)
    }

    func testTrustAndReadBack() throws {
        let store = makeStore()
        let host = KnownHost(
            connectionID: UUID(),
            fingerprintSHA256: "SHA256:abcdef",
            algorithm: "ssh-ed25519",
            host: "example.com",
            port: 22
        )
        try store.trust(host)
        XCTAssertEqual(store.all().count, 1)
        XCTAssertEqual(try store.host(for: host.connectionID)?.fingerprintSHA256, "SHA256:abcdef")
    }

    func testLastVerifiedIsSavedAtMostDaily() throws {
        let store = makeStore()
        let verified = Date(timeIntervalSince1970: 1_800_000_000)
        let host = KnownHost(connectionID: UUID(), fingerprintSHA256: "SHA256:abc", algorithm: "ssh-ed25519",
                             host: "example.com", port: 22, lastVerified: verified)
        try store.trust(host)
        store.updateLastVerified(host, now: verified.addingTimeInterval(3600))
        XCTAssertEqual(try store.host(for: host.connectionID)?.lastVerified, verified, "no write within a day")
        let later = verified.addingTimeInterval(25 * 3600)
        store.updateLastVerified(host, now: later)
        XCTAssertEqual(try store.host(for: host.connectionID)?.lastVerified, later)
    }

    func testTrustReplacesExistingForSameConnection() throws {
        let store = makeStore()
        let id = UUID()
        try store.trust(KnownHost(connectionID: id, fingerprintSHA256: "SHA256:old",
                                  algorithm: "ssh-ed25519", host: "h", port: 22))
        try store.trust(KnownHost(connectionID: id, fingerprintSHA256: "SHA256:new",
                                  algorithm: "ssh-ed25519", host: "h", port: 22))
        XCTAssertEqual(store.all().count, 1)
        XCTAssertEqual(try store.host(for: id)?.fingerprintSHA256, "SHA256:new")
    }

    func testForget() throws {
        let store = makeStore()
        let id = UUID()
        try store.trust(KnownHost(connectionID: id, fingerprintSHA256: "f",
                                  algorithm: "ssh-ed25519", host: "h", port: 22))
        try store.forget(connectionID: id)
        XCTAssertNil(try store.host(for: id))
    }

    func testMultipleConnectionsCoexist() throws {
        let store = makeStore()
        let a = UUID(), b = UUID()
        try store.trust(KnownHost(connectionID: a, fingerprintSHA256: "fa",
                                  algorithm: "ssh-ed25519", host: "a.example.com", port: 22))
        try store.trust(KnownHost(connectionID: b, fingerprintSHA256: "fb",
                                  algorithm: "ssh-rsa", host: "b.example.com", port: 2222))
        XCTAssertEqual(store.all().count, 2)
        XCTAssertEqual(try store.host(for: a)?.fingerprintSHA256, "fa")
        XCTAssertEqual(try store.host(for: b)?.fingerprintSHA256, "fb")
    }

    /// A session pool connects several sessions at once, and each trusts a
    /// new host. Unserialized, those read-modify-writes dropped entries and
    /// could deadlock inside the legacy keychain.
    func testConcurrentTrustsKeepEveryEntry() async throws {
        let store = makeStore()
        let service = service ?? ""
        addTeardownBlock {
            try? KeychainStore(service: service, accessGroup: nil).remove(account: "moor.knownhosts.v1")
        }
        let ids = (0..<12).map { _ in UUID() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask {
                    try store.trust(KnownHost(connectionID: id, fingerprintSHA256: "f\(index)",
                                              algorithm: "ssh-ed25519", host: "h\(index)", port: 22))
                    _ = try? store.host(for: id)
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(Set(store.all().map(\.connectionID)), Set(ids))
    }

    func testUnreadableListThrowsInsteadOfLookingEmpty() throws {
        // A damaged list stands in for one the Keychain refuses to return.
        let keychain = KeychainStore(service: service, accessGroup: nil)
        try keychain.set("not json", for: "moor.knownhosts.v1")
        let store = KnownHostStore(keychain: keychain)
        XCTAssertThrowsError(try store.host(for: UUID()), "an unreadable list must not look like an unknown host")
        let host = KnownHost(connectionID: UUID(), fingerprintSHA256: "f", algorithm: "ssh-ed25519", host: "h", port: 22)
        XCTAssertThrowsError(try store.trust(host), "trusting must not replace a list it couldn't read")
        XCTAssertEqual(try keychain.string(for: "moor.knownhosts.v1"), "not json")
        XCTAssertEqual(store.all(), [], "display falls back to empty")
    }
}
