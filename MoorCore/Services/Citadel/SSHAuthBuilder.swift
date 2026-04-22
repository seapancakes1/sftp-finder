import Foundation
import Citadel
import Crypto
import _CryptoExtras

public enum SSHAuthBuildError: LocalizedError, Equatable {
    case missingPassword
    case cannotReadKeyFile(path: String)
    case unsupportedKeyFormat
    case wrongPassphrase

    public var errorDescription: String? {
        switch self {
        case .missingPassword: return "No password stored for this connection."
        case .cannotReadKeyFile(let path): return "Couldn't read the private key at \(path)."
        case .unsupportedKeyFormat: return "This private key format isn't supported yet (Ed25519 and RSA are)."
        case .wrongPassphrase: return "The passphrase didn't decrypt the private key."
        }
    }
}

enum SSHAuthBuilder {
    static func buildMethod(
        username: String,
        resolved: ResolvedCredentials
    ) throws -> SSHAuthenticationMethod {
        switch resolved {
        case .password(let pw):
            return .passwordBased(username: username, password: pw)
        case .privateKey(let keyPath, let passphrase):
            return try buildKeyAuth(username: username, keyPath: keyPath, passphrase: passphrase)
        }
    }

    private static func buildKeyAuth(
        username: String,
        keyPath: URL,
        passphrase: String?
    ) throws -> SSHAuthenticationMethod {
        let contents: String
        do {
            contents = try String(contentsOf: keyPath, encoding: .utf8)
        } catch {
            throw SSHAuthBuildError.cannotReadKeyFile(path: keyPath.path)
        }
        let passphraseData = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }

        // Ed25519 first (most common modern key), then RSA. Citadel throws on mismatch.
        if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: contents, decryptionKey: passphraseData) {
            return .ed25519(username: username, privateKey: key)
        }
        if let key = try? Insecure.RSA.PrivateKey(sshRsa: contents, decryptionKey: passphraseData) {
            return .rsa(username: username, privateKey: key)
        }
        // If both failed and we had a passphrase, most likely the passphrase is wrong.
        // Without a passphrase, the key format is something we don't handle yet.
        if passphrase != nil {
            throw SSHAuthBuildError.wrongPassphrase
        }
        throw SSHAuthBuildError.unsupportedKeyFormat
    }
}

/// Materialized secrets pulled from the Keychain for a single connect attempt.
/// Never stored on disk, never logged.
public enum ResolvedCredentials: Sendable {
    case password(String)
    case privateKey(keyPath: URL, passphrase: String?)
}
