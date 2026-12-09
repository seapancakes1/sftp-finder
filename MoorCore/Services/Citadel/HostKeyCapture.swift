import Foundation
import NIOCore
import NIOSSH
import Crypto

/// A stable-across-sessions fingerprint derived from a host key. The SHA-256
/// hash is computed over `String(describing: NIOSSHPublicKey)` — swift-nio-ssh
/// doesn't expose the canonical wire-format serialization publicly, and the
/// string form is stable (includes the type + base64 body). Stored fingerprints
/// produced this way compare reliably against future connects to the same host.
public struct HostKeyFingerprint: Hashable, Sendable {
    public let algorithm: String
    public let sha256: String

    public var display: String { "\(algorithm) \(sha256)" }
}

extension NIOSSHPublicKey {
    func moorFingerprint() -> HostKeyFingerprint {
        let description = String(describing: self)
        let algorithm = description.split(separator: " ").first.map(String.init) ?? "ssh-unknown"
        let digest = SHA256.hash(data: Data(description.utf8))
        let b64 = Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return HostKeyFingerprint(algorithm: algorithm, sha256: "SHA256:\(b64)")
    }
}

/// Thrown when the server presents a host key that differs from the one we
/// previously trusted for this connection. Blocks MITM attacks at the cost
/// of requiring the user to explicitly re-approve legitimate key rotations.
public struct HostKeyMismatchError: LocalizedError, Sendable {
    public let connectionID: UUID
    public let expected: KnownHost
    public let actual: HostKeyFingerprint

    public var errorDescription: String? {
        """
        The server's identity has changed since you last connected. \
        This could mean the server was reinstalled — or that someone is \
        impersonating it. Expected \(expected.fingerprintSHA256); got \(actual.sha256).
        """
    }
}

/// Trust-on-first-use host key validator. Captures the presented key during
/// handshake, checks it against the shared Keychain store, and:
/// - accepts + flags for persistence if this connection has no stored host
/// - accepts + marks verified if the fingerprint matches what's stored
/// - rejects the handshake with `HostKeyMismatchError` if it doesn't match
final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let store: KnownHostStore
    private let connectionID: UUID
    private let host: String
    private let port: Int

    private let lock = NSLock()
    private var _capturedKey: NIOSSHPublicKey?
    private var _outcome: Outcome = .pending

    enum Outcome {
        case pending
        case matched(KnownHost)
        case newHost
        case mismatch(expected: KnownHost, actual: HostKeyFingerprint)
        /// The trusted-host list couldn't be read, so the key wasn't checked.
        case unverifiable
    }

    init(store: KnownHostStore, connectionID: UUID, host: String, port: Int) {
        self.store = store
        self.connectionID = connectionID
        self.host = host
        self.port = port
    }

    var capturedFingerprint: HostKeyFingerprint? {
        lock.lock(); defer { lock.unlock() }
        return _capturedKey?.moorFingerprint()
    }

    var outcome: Outcome {
        lock.lock(); defer { lock.unlock() }
        return _outcome
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fingerprint = hostKey.moorFingerprint()
        lock.lock()
        _capturedKey = hostKey

        let stored: KnownHost?
        do {
            stored = try store.host(for: connectionID)
        } catch {
            // Can't tell a new server from a changed key: refuse.
            _outcome = .unverifiable
            lock.unlock()
            validationCompletePromise.fail(error)
            return
        }
        if let known = stored {
            if known.fingerprintSHA256 == fingerprint.sha256 {
                _outcome = .matched(known)
                lock.unlock()
                validationCompletePromise.succeed(())
            } else {
                _outcome = .mismatch(expected: known, actual: fingerprint)
                let err = HostKeyMismatchError(connectionID: connectionID, expected: known, actual: fingerprint)
                lock.unlock()
                validationCompletePromise.fail(err)
            }
        } else {
            _outcome = .newHost
            lock.unlock()
            validationCompletePromise.succeed(())
        }
    }

    /// Called by the caller after a successful connect. If this was a first
    /// encounter (TOFU), persists the fingerprint so subsequent connects
    /// verify against it. Returns the stored KnownHost if one was written.
    @discardableResult
    func persistIfNeeded() -> KnownHost? {
        guard case .newHost = outcome, let fingerprint = capturedFingerprint else { return nil }
        let host = KnownHost(
            connectionID: connectionID,
            fingerprintSHA256: fingerprint.sha256,
            algorithm: fingerprint.algorithm,
            host: self.host,
            port: port
        )
        try? store.trust(host)
        return host
    }
}
