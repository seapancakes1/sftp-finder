import Foundation
import NIOCore
import NIOSSH
import Crypto

/// Captures the host key presented during SSH handshake while using an accept-any
/// trust policy, so the UI can surface a fingerprint. Phase 5 replaces this with a
/// known-hosts store and explicit accept/reject UI.
final class HostKeyCaptureDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _capturedKey: NIOSSHPublicKey?

    var capturedKey: NIOSSHPublicKey? {
        lock.lock(); defer { lock.unlock() }
        return _capturedKey
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        lock.lock()
        _capturedKey = hostKey
        lock.unlock()
        validationCompletePromise.succeed(())
    }
}

public struct HostKeyFingerprint: Hashable, Sendable {
    public let algorithm: String
    public let sha256: String

    public var display: String { "\(algorithm) \(sha256)" }
}

extension NIOSSHPublicKey {
    // TODO(Phase 5): swap to canonical OpenSSH wire-format serialization so this
    // matches `ssh-keygen -lf`. For Phase 2 we just need a stable identifier the
    // user can eyeball.
    func moorFingerprint() -> HostKeyFingerprint {
        let description = String(describing: self)
        let algorithm = description.split(separator: " ").first.map(String.init) ?? "ssh-unknown"
        let data = Data(description.utf8)
        let digest = SHA256.hash(data: data)
        let b64 = Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return HostKeyFingerprint(algorithm: algorithm, sha256: "SHA256:\(b64)")
    }
}
