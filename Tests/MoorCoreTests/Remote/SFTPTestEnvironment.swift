import Foundation
import XCTest
@testable import MoorCore

/// Connection details for the throwaway local SFTP server started by
/// `scripts/test-sftp-server.sh`. xcodebuild forwards `TEST_RUNNER_<NAME>`
/// to the test process as `<NAME>`, so tests read the unprefixed names.
///
/// Every test that touches the server works inside its own UUID-named
/// directory under `root` and removes it afterwards; nothing outside
/// `root` is ever touched.
struct SFTPTestEnvironment {
    let host: String
    let port: Int
    let user: String
    let keyPath: String
    let root: String

    static func load() throws -> SFTPTestEnvironment {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["MOOR_TEST_SFTP_HOST"], !host.isEmpty,
              let portString = env["MOOR_TEST_SFTP_PORT"], let port = Int(portString),
              let user = env["MOOR_TEST_SFTP_USER"], !user.isEmpty,
              let key = env["MOOR_TEST_SFTP_KEY"], !key.isEmpty,
              let root = env["MOOR_TEST_SFTP_ROOT"], !root.isEmpty else {
            throw XCTSkip("MOOR_TEST_SFTP_* not set; run scripts/test-sftp-server.sh start and pass TEST_RUNNER_MOOR_TEST_SFTP_* to xcodebuild")
        }
        return SFTPTestEnvironment(host: host, port: port, user: user, keyPath: key, root: RemotePath.normalize(root))
    }

    var keyPEM: String {
        get throws { try String(contentsOfFile: keyPath, encoding: .utf8) }
    }

    func credentials() throws -> ResolvedCredentials {
        .privateKeyMaterial(pem: try keyPEM, passphrase: nil)
    }

    func connection(id: UUID = UUID()) -> ServerConnection {
        ServerConnection(
            id: id,
            nickname: "moor-test",
            networkProtocol: .sftp,
            host: host,
            port: port,
            username: user,
            authentication: .privateKey(path: URL(fileURLWithPath: keyPath), passphraseKeychainReference: nil)
        )
    }

    /// A fresh, unique scratch directory path under `root` (not yet created).
    func makeScratchPath() -> String {
        RemotePath.appending("moor-r1-\(UUID().uuidString)", to: root)
    }
}

/// Known-hosts store backed by a throwaway Keychain service so tests never
/// touch the user's real trust decisions. Call `cleanup()` in teardown.
struct TestKnownHosts {
    let keychain: KeychainStore
    let store: KnownHostStore

    init() {
        keychain = KeychainStore(service: "io.moor.Moor.tests.knownhosts.\(UUID().uuidString)", accessGroup: nil)
        store = KnownHostStore(keychain: keychain)
    }

    func cleanup() {
        // Everything under the throwaway service, whichever account a
        // late trust write used.
        try? keychain.removeAllItems()
    }
}
