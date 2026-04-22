import Foundation

/// A host key previously approved for a specific server. Keyed by connection
/// UUID since the same host:port can be reached under different nicknames
/// and we want each saved connection to have its own trust decision.
public struct KnownHost: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID { connectionID }
    public let connectionID: UUID
    public var fingerprintSHA256: String
    public var algorithm: String
    public var host: String
    public var port: Int
    public var firstSeen: Date
    public var lastVerified: Date

    public init(
        connectionID: UUID,
        fingerprintSHA256: String,
        algorithm: String,
        host: String,
        port: Int,
        firstSeen: Date = Date(),
        lastVerified: Date = Date()
    ) {
        self.connectionID = connectionID
        self.fingerprintSHA256 = fingerprintSHA256
        self.algorithm = algorithm
        self.host = host
        self.port = port
        self.firstSeen = firstSeen
        self.lastVerified = lastVerified
    }

    public var display: String { "\(algorithm) \(fingerprintSHA256)" }
}
