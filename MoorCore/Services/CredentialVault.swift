import Foundation

/// Thin wrapper around KeychainStore that namespaces secrets by connection id.
/// The main app and the File Provider extension both resolve credentials through
/// this type so the two stay in sync via the shared Keychain access group.
public struct CredentialVault: Sendable {
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    public func setPassword(_ password: String, for connectionID: UUID) throws {
        try keychain.set(password, for: Self.passwordAccount(id: connectionID))
    }

    public func password(for connectionID: UUID) throws -> String {
        try keychain.string(for: Self.passwordAccount(id: connectionID))
    }

    public func setPassphrase(_ passphrase: String, for connectionID: UUID) throws {
        try keychain.set(passphrase, for: Self.passphraseAccount(id: connectionID))
    }

    public func passphrase(for connectionID: UUID) throws -> String? {
        do {
            return try keychain.string(for: Self.passphraseAccount(id: connectionID))
        } catch KeychainError.itemNotFound {
            return nil
        }
    }

    public func removeAll(for connectionID: UUID) throws {
        try keychain.remove(account: Self.passwordAccount(id: connectionID))
        try keychain.remove(account: Self.passphraseAccount(id: connectionID))
    }

    /// Resolves the materialized credentials for a live connect attempt.
    public func resolve(for connection: ServerConnection) throws -> ResolvedCredentials {
        switch connection.authentication {
        case .password:
            let pw = try password(for: connection.id)
            return .password(pw)
        case .privateKey(let keyURL, let passphraseKeychainReference):
            let passphrase: String?
            if passphraseKeychainReference != nil {
                passphrase = try self.passphrase(for: connection.id)
            } else {
                passphrase = nil
            }
            return .privateKey(keyPath: keyURL, passphrase: passphrase)
        }
    }

    private static func passwordAccount(id: UUID) -> String {
        "connection.\(id.uuidString).password"
    }

    private static func passphraseAccount(id: UUID) -> String {
        "connection.\(id.uuidString).passphrase"
    }
}
