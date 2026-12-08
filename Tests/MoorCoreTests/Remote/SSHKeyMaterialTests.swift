import XCTest
import Crypto
@testable import MoorCore

/// ECDSA key parsing, key-material credentials and their Keychain storage.
/// Keys are generated with the system's ssh-keygen into a temp directory.
final class SSHKeyMaterialTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else {
            throw XCTSkip("ssh-keygen not available")
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("moor-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Returns (private key text, public key point from the .pub file).
    private func generate(_ arguments: [String], passphrase: String = "") throws -> (String, Data) {
        let path = directory.appendingPathComponent(UUID().uuidString).path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-N", passphrase, "-C", "test", "-f", path] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let privateKey = try String(contentsOfFile: path, encoding: .utf8)
        let publicLine = try String(contentsOfFile: path + ".pub", encoding: .utf8)
        let fields = publicLine.split(separator: " ")
        let blob = try XCTUnwrap(Data(base64Encoded: String(fields[1])))
        return (privateKey, Self.lastWireString(in: blob))
    }

    /// The last SSH string in an ecdsa public key blob is the point Q.
    private static func lastWireString(in blob: Data) -> Data {
        var offset = 0
        var last = Data()
        let bytes = [UInt8](blob)
        while offset + 4 <= bytes.count {
            let length = bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard offset + length <= bytes.count else { break }
            last = Data(bytes[offset..<offset + length])
            offset += length
        }
        return last
    }

    func testOpenSSHFormatECDSAKeys() throws {
        let (p256, q256) = try generate(["-t", "ecdsa", "-b", "256"])
        guard case .p256(let k256) = try ECDSAKeyParser.parse(p256) else { return XCTFail("expected P-256") }
        XCTAssertEqual(k256.publicKey.x963Representation, q256)

        let (p384, q384) = try generate(["-t", "ecdsa", "-b", "384"])
        guard case .p384(let k384) = try ECDSAKeyParser.parse(p384) else { return XCTFail("expected P-384") }
        XCTAssertEqual(k384.publicKey.x963Representation, q384)

        let (p521, q521) = try generate(["-t", "ecdsa", "-b", "521"])
        guard case .p521(let k521) = try ECDSAKeyParser.parse(p521) else { return XCTFail("expected P-521") }
        XCTAssertEqual(k521.publicKey.x963Representation, q521)

        XCTAssertNoThrow(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: p521, passphrase: nil))
    }

    func testPEMFormatECDSAKey() throws {
        // macOS's ssh-keygen -m PEM writes SEC1 with explicit curve
        // parameters, which CryptoKit's pemRepresentation rejects.
        let (pem256, q256) = try generate(["-t", "ecdsa", "-b", "256", "-m", "PEM"])
        XCTAssertTrue(pem256.hasPrefix("-----BEGIN EC PRIVATE KEY-----"))
        guard case .p256(let k256) = try ECDSAKeyParser.parse(pem256) else { return XCTFail("expected P-256") }
        XCTAssertEqual(k256.publicKey.x963Representation, q256)

        let (pem384, q384) = try generate(["-t", "ecdsa", "-b", "384", "-m", "PEM"])
        guard case .p384(let k384) = try ECDSAKeyParser.parse(pem384) else { return XCTFail("expected P-384") }
        XCTAssertEqual(k384.publicKey.x963Representation, q384)

        let (pem521, q521) = try generate(["-t", "ecdsa", "-b", "521", "-m", "PEM"])
        guard case .p521(let k521) = try ECDSAKeyParser.parse(pem521) else { return XCTFail("expected P-521") }
        XCTAssertEqual(k521.publicKey.x963Representation, q521)

        XCTAssertNoThrow(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: pem384, passphrase: nil))

        let (encrypted, _) = try generate(["-t", "ecdsa", "-b", "256", "-m", "PEM"], passphrase: "secret")
        XCTAssertThrowsError(try ECDSAKeyParser.parse(encrypted)) {
            XCTAssertEqual($0 as? ECDSAKeyParser.ParseError, .encrypted)
        }
        XCTAssertThrowsError(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: encrypted, passphrase: "secret")) {
            XCTAssertEqual($0 as? SSHAuthBuildError, .encryptedECDSAKeyUnsupported)
        }
    }

    func testEncryptedECDSAKeyIsReportedClearly() throws {
        let (pem, _) = try generate(["-t", "ecdsa", "-b", "256"], passphrase: "secret")
        XCTAssertThrowsError(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: pem, passphrase: "secret")) {
            XCTAssertEqual($0 as? SSHAuthBuildError, .encryptedECDSAKeyUnsupported)
        }
    }

    func testEd25519AndRSAStillWork() throws {
        let (ed, _) = try generate(["-t", "ed25519"])
        XCTAssertNoThrow(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: ed, passphrase: nil))
        XCTAssertThrowsError(try ECDSAKeyParser.parse(ed)) {
            XCTAssertEqual($0 as? ECDSAKeyParser.ParseError, .notECDSA)
        }
        let (rsa, _) = try generate(["-t", "rsa", "-b", "2048"])
        XCTAssertNoThrow(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: rsa, passphrase: nil))
        let (encrypted, _) = try generate(["-t", "ed25519"], passphrase: "pw")
        XCTAssertNoThrow(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: encrypted, passphrase: "pw"))
        XCTAssertThrowsError(try SSHAuthBuilder.buildKeyAuth(username: "u", contents: encrypted, passphrase: "wrong")) {
            XCTAssertEqual($0 as? SSHAuthBuildError, .wrongPassphrase)
        }
    }

    func testKeyMaterialAndLegacyPathCredentials() throws {
        let (ed, _) = try generate(["-t", "ed25519"])
        XCTAssertNoThrow(try SSHAuthBuilder.buildMethod(username: "u", resolved: .privateKeyMaterial(pem: ed, passphrase: nil)))
        let keyFile = directory.appendingPathComponent("legacy")
        try ed.write(to: keyFile, atomically: true, encoding: .utf8)
        XCTAssertNoThrow(try SSHAuthBuilder.buildMethod(username: "u", resolved: .privateKey(keyPath: keyFile, passphrase: nil)))
        XCTAssertThrowsError(try SSHAuthBuilder.buildMethod(
            username: "u", resolved: .privateKey(keyPath: directory.appendingPathComponent("missing"), passphrase: nil)
        )) {
            XCTAssertEqual($0 as? SSHAuthBuildError, .cannotReadKeyFile(path: self.directory.appendingPathComponent("missing").path))
        }
    }

    func testVaultStoresKeyMaterialAndResolvePrefersIt() throws {
        let keychain = KeychainStore(service: "io.moor.Moor.tests.\(UUID().uuidString)", accessGroup: nil)
        let vault = CredentialVault(keychain: keychain)
        let id = UUID()
        defer { try? vault.removeAll(for: id) }
        let connection = ServerConnection(
            id: id, nickname: "k", networkProtocol: .sftp, host: "h", username: "u",
            authentication: .privateKey(path: URL(fileURLWithPath: "/nonexistent/key"), passphraseKeychainReference: "ref")
        )
        try vault.setPassphrase("pp", for: id)

        XCTAssertNil(try vault.privateKeyMaterial(for: id))
        guard case .privateKey(let path, let passphrase) = try vault.resolve(for: connection) else {
            return XCTFail("expected the legacy path without stored material")
        }
        XCTAssertEqual(path.path, "/nonexistent/key")
        XCTAssertEqual(passphrase, "pp")

        try vault.setPrivateKey(pem: "PEM TEXT", for: id)
        XCTAssertEqual(try vault.privateKeyMaterial(for: id), "PEM TEXT")
        guard case .privateKeyMaterial(let pem, let pass) = try vault.resolve(for: connection) else {
            return XCTFail("expected stored key material")
        }
        XCTAssertEqual(pem, "PEM TEXT")
        XCTAssertEqual(pass, "pp")

        try vault.removePrivateKey(for: id)
        XCTAssertNil(try vault.privateKeyMaterial(for: id))
        try vault.setPrivateKey(pem: "again", for: id)
        try vault.removeAll(for: id)
        XCTAssertNil(try vault.privateKeyMaterial(for: id))
    }
}
