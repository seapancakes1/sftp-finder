import Foundation

public enum ConnectionStoreError: Error, Equatable {
    case appGroupUnavailable
    case encodingFailed
    case decodingFailed
}

/// Persists non-secret connection metadata as a JSON blob in the shared
/// Keychain access group.
///
/// Why the Keychain and not the App Group container file system?
/// A File Provider extension on macOS runs under a restrictive sandbox profile
/// that denies generic file-read access to the root of the shared App Group
/// container — you get `containerURL` successfully but any `Data(contentsOf:)`
/// on a regular file in there fails with POSIX `EPERM`. The shared Keychain
/// access group is the only reliable cross-process channel we've verified
/// (credentials already flow through it).
///
/// Secrets (passwords, passphrases) still live in Keychain via `CredentialVault`
/// — this type stores the non-secret metadata list alongside them.
public struct ConnectionStore: @unchecked Sendable {
    public static let defaultSuiteName = AppGroup.identifier
    private static let storageAccount = "moor.connections.v1"

    private let keychain: KeychainStore

    public init(suiteName: String = ConnectionStore.defaultSuiteName) throws {
        self.keychain = KeychainStore()
    }

    public init(keychain: KeychainStore) {
        self.keychain = keychain
    }

    public func load() throws -> [ServerConnection] {
        let json: String
        do {
            json = try keychain.string(for: Self.storageAccount)
        } catch KeychainError.itemNotFound {
            return []
        } catch {
            MoorLog.app.error("ConnectionStore.load keychain read failed: \(String(describing: error), privacy: .public)")
            throw ConnectionStoreError.decodingFailed
        }
        guard let data = json.data(using: .utf8), !data.isEmpty else { return [] }
        do {
            return try JSONDecoder().decode([ServerConnection].self, from: data)
        } catch {
            MoorLog.app.error("ConnectionStore.load decode failure: \(String(describing: error), privacy: .public)")
            throw ConnectionStoreError.decodingFailed
        }
    }

    public func save(_ connections: [ServerConnection]) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(connections)
        } catch {
            throw ConnectionStoreError.encodingFailed
        }
        guard let json = String(data: data, encoding: .utf8) else {
            throw ConnectionStoreError.encodingFailed
        }
        do {
            try keychain.set(json, for: Self.storageAccount)
        } catch {
            MoorLog.app.error("ConnectionStore.save keychain write failed: \(String(describing: error), privacy: .public)")
            throw ConnectionStoreError.encodingFailed
        }
        SyncSharedState.bumpConfigurationRevision()
    }
}
