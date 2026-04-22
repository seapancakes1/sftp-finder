import XCTest
@testable import MoorCore

final class CredentialVaultTests: XCTestCase {
    private func makeVault() -> (CredentialVault, () -> Void) {
        let service = "co.later.Moor.tests.\(UUID().uuidString)"
        let keychain = KeychainStore(service: service, accessGroup: nil)
        let vault = CredentialVault(keychain: keychain)
        let cleanup: () -> Void = { /* tests cleanup per-id below */ }
        return (vault, cleanup)
    }

    func testPasswordRoundTrip() throws {
        let (vault, cleanup) = makeVault()
        defer { cleanup() }
        let id = UUID()
        try vault.setPassword("hunter2", for: id)
        XCTAssertEqual(try vault.password(for: id), "hunter2")
        try vault.removeAll(for: id)
    }

    func testPassphraseOptionalRead() throws {
        let (vault, cleanup) = makeVault()
        defer { cleanup() }
        let id = UUID()
        XCTAssertNil(try vault.passphrase(for: id))
        try vault.setPassphrase("keymagic", for: id)
        XCTAssertEqual(try vault.passphrase(for: id), "keymagic")
        try vault.removeAll(for: id)
    }

    func testResolveForPasswordConnection() throws {
        let (vault, cleanup) = makeVault()
        defer { cleanup() }
        let id = UUID()
        try vault.setPassword("s3cr3t", for: id)
        let connection = ServerConnection(
            id: id,
            nickname: "N",
            networkProtocol: .sftp,
            host: "h",
            username: "u",
            authentication: .password(keychainReference: id.uuidString)
        )
        let resolved = try vault.resolve(for: connection)
        if case .password(let pw) = resolved {
            XCTAssertEqual(pw, "s3cr3t")
        } else {
            XCTFail("expected .password")
        }
        try vault.removeAll(for: id)
    }

    func testResolveForKeyConnectionWithoutPassphrase() throws {
        let (vault, _) = makeVault()
        let id = UUID()
        let url = URL(fileURLWithPath: "/tmp/key.pem")
        let connection = ServerConnection(
            id: id,
            nickname: "N",
            networkProtocol: .sftp,
            host: "h",
            username: "u",
            authentication: .privateKey(path: url, passphraseKeychainReference: nil)
        )
        let resolved = try vault.resolve(for: connection)
        if case .privateKey(let keyPath, let pass) = resolved {
            XCTAssertEqual(keyPath.path, url.path)
            XCTAssertNil(pass)
        } else {
            XCTFail("expected .privateKey")
        }
    }
}
