import Foundation

/// A position in a database's change journal. `epoch` identifies the database
/// incarnation; an anchor from another epoch is never valid.
public struct SyncAnchor: Hashable, Sendable {
    public let epoch: UUID
    public let sequence: Int64

    public init(epoch: UUID, sequence: Int64) {
        self.epoch = epoch
        self.sequence = sequence
    }

    public enum DecodingError: Error, Equatable {
        case malformed
    }

    private static let version: UInt8 = 1
    /// version (1) + epoch (16) + sequence (8, big endian).
    private static let encodedLength = 25

    /// Stable encoding: `[version][16 epoch bytes][8 byte big-endian sequence]`.
    public var encoded: Data {
        var data = Data([Self.version])
        withUnsafeBytes(of: epoch.uuid) { data.append(contentsOf: $0) }
        var be = UInt64(bitPattern: sequence).bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        return data
    }

    public init(decoding data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count == Self.encodedLength, bytes[0] == Self.version else {
            throw DecodingError.malformed
        }
        let b = Array(bytes[1..<17])
        let tuple: uuid_t = (
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        )
        var raw: UInt64 = 0
        for byte in bytes[17..<25] { raw = (raw << 8) | UInt64(byte) }
        let sequence = Int64(bitPattern: raw)
        guard sequence >= 0 else { throw DecodingError.malformed }
        self.epoch = UUID(uuid: tuple)
        self.sequence = sequence
    }
}
