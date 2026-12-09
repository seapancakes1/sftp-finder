import Foundation
import Citadel
import Crypto
import _CryptoExtras

public enum SSHAuthBuildError: LocalizedError, Equatable {
    case missingPassword
    case cannotReadKeyFile(path: String)
    case unsupportedKeyFormat
    case wrongPassphrase
    /// A passphrase-protected ECDSA key in OpenSSH format. Citadel 0.12.1
    /// only decrypts Ed25519 and RSA keys.
    case encryptedECDSAKeyUnsupported

    public var errorDescription: String? {
        switch self {
        case .missingPassword: return "No password stored for this connection."
        case .cannotReadKeyFile(let path): return "Couldn't read the private key at \(path)."
        case .unsupportedKeyFormat: return "This private key format isn't supported yet (Ed25519, RSA and ECDSA are)."
        case .wrongPassphrase: return "The passphrase didn't decrypt the private key."
        case .encryptedECDSAKeyUnsupported:
            return "Passphrase-protected ECDSA keys aren't supported yet. Remove the passphrase (ssh-keygen -p) or use an Ed25519 key."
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
            let contents: String
            do {
                contents = try String(contentsOf: keyPath, encoding: .utf8)
            } catch {
                throw SSHAuthBuildError.cannotReadKeyFile(path: keyPath.path)
            }
            return try buildKeyAuth(username: username, contents: contents, passphrase: passphrase)
        case .privateKeyMaterial(let pem, let passphrase):
            return try buildKeyAuth(username: username, contents: pem, passphrase: passphrase)
        }
    }

    static func buildKeyAuth(
        username: String,
        contents: String,
        passphrase: String?
    ) throws -> SSHAuthenticationMethod {
        let passphraseData = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }

        // Ed25519 first (most common modern key), then RSA. Citadel throws on mismatch.
        if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: contents, decryptionKey: passphraseData) {
            return .ed25519(username: username, privateKey: key)
        }
        if let key = try? Insecure.RSA.PrivateKey(sshRsa: contents, decryptionKey: passphraseData) {
            return .rsa(username: username, privateKey: key)
        }
        do {
            switch try ECDSAKeyParser.parse(contents) {
            case .p256(let key): return .p256(username: username, privateKey: key)
            case .p384(let key): return .p384(username: username, privateKey: key)
            case .p521(let key): return .p521(username: username, privateKey: key)
            }
        } catch ECDSAKeyParser.ParseError.encrypted {
            throw SSHAuthBuildError.encryptedECDSAKeyUnsupported
        } catch {
            // Not ECDSA either; fall through.
        }
        // If everything failed and we had a passphrase, most likely the passphrase is wrong.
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
    /// Legacy: the key is read from `keyPath` at connect time. Doesn't work
    /// inside the sandboxed File Provider extension, which can't read
    /// arbitrary paths; prefer `.privateKeyMaterial`.
    case privateKey(keyPath: URL, passphrase: String?)
    /// The key itself (OpenSSH or PEM text), as stored in the Keychain by
    /// `CredentialVault.setPrivateKey(pem:for:)`.
    case privateKeyMaterial(pem: String, passphrase: String?)
}
