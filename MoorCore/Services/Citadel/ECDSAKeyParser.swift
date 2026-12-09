import Foundation
import Crypto

/// ECDSA private keys for SSH public-key auth.
///
/// Citadel 0.12.1 can *authenticate* with P-256/384/521 keys
/// (`SSHAuthenticationMethod.p256/p384/p521`) but only *parses* Ed25519 and
/// RSA keys from the OpenSSH container. This fills the gap for:
/// - OpenSSH-format keys (`-----BEGIN OPENSSH PRIVATE KEY-----`, what
///   `ssh-keygen -t ecdsa` writes) that are NOT passphrase-protected, and
/// - PEM keys (`-----BEGIN EC PRIVATE KEY-----` SEC1 or
///   `-----BEGIN PRIVATE KEY-----` PKCS#8), unencrypted, via CryptoKit,
///   plus SEC1 keys with explicit curve parameters (what macOS's
///   `ssh-keygen -m PEM` writes), which CryptoKit rejects.
///
/// Passphrase-protected OpenSSH ECDSA keys need bcrypt-pbkdf + AES, which
/// Citadel implements only internally; those throw `.encrypted`.
enum ECDSAKeyParser {
    enum Key {
        case p256(P256.Signing.PrivateKey)
        case p384(P384.Signing.PrivateKey)
        case p521(P521.Signing.PrivateKey)
    }

    enum ParseError: Error, Equatable {
        /// Not an ECDSA key (or not a format this parser understands).
        case notECDSA
        /// An ECDSA key protected by a passphrase; not supported.
        case encrypted
        /// Looked like an ECDSA key but the structure was invalid.
        case malformed
    }

    static func parse(_ contents: String) throws -> Key {
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(openSSHHeader) {
            return try parseOpenSSH(trimmed)
        }
        if trimmed.hasPrefix("-----BEGIN EC PRIVATE KEY-----") || trimmed.hasPrefix("-----BEGIN PRIVATE KEY-----") {
            if trimmed.contains("Proc-Type: 4,ENCRYPTED") { throw ParseError.encrypted }
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) { return .p256(key) }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) { return .p384(key) }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) { return .p521(key) }
            // CryptoKit only accepts named curves. macOS's ssh-keygen -m PEM
            // (LibreSSL) writes SEC1 keys with explicit curve parameters.
            if trimmed.hasPrefix("-----BEGIN EC PRIVATE KEY-----") {
                return try parseSEC1(trimmed)
            }
            throw ParseError.notECDSA
        }
        if trimmed.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----") {
            throw ParseError.encrypted
        }
        throw ParseError.notECDSA
    }

    // MARK: - OpenSSH container (PROTOCOL.key)

    private static let openSSHHeader = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let openSSHFooter = "-----END OPENSSH PRIVATE KEY-----"

    private static func parseOpenSSH(_ pem: String) throws -> Key {
        guard let footerRange = pem.range(of: openSSHFooter) else { throw ParseError.malformed }
        let body = pem[pem.index(pem.startIndex, offsetBy: openSSHHeader.count)..<footerRange.lowerBound]
        let base64 = body.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(base64)) else { throw ParseError.malformed }

        var reader = SSHWireReader(data)
        let magic = Array("openssh-key-v1".utf8) + [0]
        guard reader.readBytes(magic.count) == magic else { throw ParseError.malformed }
        guard let cipher = reader.readString(), let kdf = reader.readString(), reader.readBlob() != nil,
              let keyCount = reader.readUInt32(), keyCount == 1,
              let publicBlob = reader.readBlob(), let privateSection = reader.readBlob() else {
            throw ParseError.malformed
        }

        // Identify the key type from the public blob first so an encrypted
        // Ed25519/RSA key is reported as "not ECDSA" (Citadel handles those).
        var publicReader = SSHWireReader(publicBlob)
        guard let publicType = publicReader.readString() else { throw ParseError.malformed }
        guard publicType.hasPrefix("ecdsa-sha2-") else { throw ParseError.notECDSA }
        guard cipher == "none", kdf == "none" else { throw ParseError.encrypted }

        var priv = SSHWireReader(privateSection)
        guard let check1 = priv.readUInt32(), let check2 = priv.readUInt32(), check1 == check2,
              let keyType = priv.readString(), keyType == publicType,
              let curve = priv.readString(),
              let publicPoint = priv.readBlob(),
              let scalar = priv.readBlob() else {
            throw ParseError.malformed
        }

        switch curve {
        case "nistp256":
            let key = try P256.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 32))
            guard key.publicKey.x963Representation == publicPoint else { throw ParseError.malformed }
            return .p256(key)
        case "nistp384":
            let key = try P384.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 48))
            guard key.publicKey.x963Representation == publicPoint else { throw ParseError.malformed }
            return .p384(key)
        case "nistp521":
            let key = try P521.Signing.PrivateKey(rawRepresentation: try fixedWidth(scalar, 66))
            guard key.publicKey.x963Representation == publicPoint else { throw ParseError.malformed }
            return .p521(key)
        default:
            throw ParseError.notECDSA
        }
    }

    // MARK: - SEC1 (RFC 5915) with explicit parameters

    /// ECPrivateKey ::= SEQUENCE { version INTEGER (1), privateKey OCTET
    /// STRING, parameters [0] OPTIONAL, publicKey [1] BIT STRING OPTIONAL }.
    /// The curve is chosen by trying each one and keeping the one whose
    /// derived public key matches the embedded one; without an embedded
    /// public key, by the scalar's width.
    private static func parseSEC1(_ pem: String) throws -> Key {
        let header = "-----BEGIN EC PRIVATE KEY-----"
        let footer = "-----END EC PRIVATE KEY-----"
        guard let footerRange = pem.range(of: footer) else { throw ParseError.malformed }
        let body = pem[pem.index(pem.startIndex, offsetBy: header.count)..<footerRange.lowerBound].filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: String(body)) else { throw ParseError.malformed }

        var outer = DERReader(der)
        guard let sequence = outer.read(), sequence.tag == 0x30 else { throw ParseError.malformed }
        var fields = DERReader(sequence.value)
        guard let version = fields.read(), version.tag == 0x02, version.value == Data([1]),
              let scalar = fields.read(), scalar.tag == 0x04 else {
            throw ParseError.malformed
        }
        var publicPoint: Data?
        while let field = fields.read() {
            guard field.tag == 0xA1 else { continue }
            var inner = DERReader(field.value)
            if let bits = inner.read(), bits.tag == 0x03, bits.value.first == 0 {
                publicPoint = bits.value.dropFirst()
            }
        }

        let stripped = scalar.value.drop(while: { $0 == 0 })
        let candidates: [(Int, (Data) throws -> (Key, Data))] = [
            (32, { let k = try P256.Signing.PrivateKey(rawRepresentation: $0); return (.p256(k), k.publicKey.x963Representation) }),
            (48, { let k = try P384.Signing.PrivateKey(rawRepresentation: $0); return (.p384(k), k.publicKey.x963Representation) }),
            (66, { let k = try P521.Signing.PrivateKey(rawRepresentation: $0); return (.p521(k), k.publicKey.x963Representation) }),
        ]
        for (width, make) in candidates where stripped.count <= width {
            guard let (key, derivedPublic) = try? make(try fixedWidth(scalar.value, width)) else { continue }
            if let publicPoint {
                if Data(publicPoint) == derivedPublic { return key }
            } else if scalar.value.count == width {
                return key
            }
        }
        throw ParseError.malformed
    }

    /// An SSH `mpint` is big-endian two's complement: a leading 0x00 is added
    /// when the top bit is set, and leading zero bytes are otherwise dropped.
    /// CryptoKit wants exactly the curve's scalar width.
    private static func fixedWidth(_ mpint: Data, _ width: Int) throws -> Data {
        let stripped = mpint.drop(while: { $0 == 0 })
        guard stripped.count <= width else { throw ParseError.malformed }
        return Data(repeating: 0, count: width - stripped.count) + stripped
    }
}

/// Minimal DER TLV reader (definite lengths only).
private struct DERReader {
    private let data: Data
    private var offset = 0

    init(_ data: Data) {
        self.data = Data(data)
    }

    mutating func read() -> (tag: UInt8, value: Data)? {
        guard offset + 2 <= data.count else { return nil }
        let tag = data[offset]
        var length = Int(data[offset + 1])
        offset += 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, offset + count <= data.count else { return nil }
            length = data[offset..<offset + count].reduce(0) { ($0 << 8) | Int($1) }
            offset += count
        }
        guard length >= 0, offset + length <= data.count else { return nil }
        defer { offset += length }
        return (tag, data.subdata(in: offset..<offset + length))
    }
}

/// Minimal reader for the SSH wire encoding (RFC 4251 §5).
private struct SSHWireReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = Data(data) // rebase indices to 0
        self.offset = 0
    }

    mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let value = data[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        offset += 4
        return value
    }

    mutating func readBytes(_ count: Int) -> [UInt8]? {
        guard count >= 0, offset + count <= data.count else { return nil }
        defer { offset += count }
        return Array(data[offset..<offset + count])
    }

    mutating func readBlob() -> Data? {
        guard let length = readUInt32(), let bytes = readBytes(Int(length)) else { return nil }
        return Data(bytes)
    }

    mutating func readString() -> String? {
        readBlob().flatMap { String(data: $0, encoding: .utf8) }
    }
}
