import Foundation

/// Single dispatch point from `NetworkProtocol` to a concrete `RemoteFileClient`.
/// Everything that connects to a server — the main app's Test Connection flow,
/// the File Provider extension's pooled clients — goes through here so the
/// protocol switch lives in one place.
public enum RemoteFileClientFactory {
    public enum Error: LocalizedError, Equatable {
        case notYetImplemented(protocolName: String)

        public var errorDescription: String? {
            switch self {
            case .notYetImplemented(let name):
                return "\(name) isn't supported yet. Use SFTP for now."
            }
        }
    }

    public static func make(
        connection: ServerConnection,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore()
    ) throws -> any RemoteFileClient {
        switch connection.networkProtocol {
        case .sftp:
            return SFTPClientCitadel(
                connectionID: connection.id,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: credentials,
                knownHosts: knownHosts
            )
        case .ftp, .ftps:
            return FTPClientCurl(
                connectionID: connection.id,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: credentials,
                tlsMode: tlsMode(for: connection)
            )
        }
    }

    public static func testConnection(
        connection: ServerConnection,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore()
    ) async throws -> ConnectionTestResult {
        switch connection.networkProtocol {
        case .sftp:
            return try await SFTPClientCitadel.testConnection(
                connectionID: connection.id,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: credentials,
                knownHosts: knownHosts
            )
        case .ftp, .ftps:
            return try await FTPClientCurl.testConnection(
                connectionID: connection.id,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: credentials,
                tlsMode: tlsMode(for: connection)
            )
        }
    }

    /// Port-based heuristic — matches what every other FTP client does.
    /// Users pasting `ftps://host:990` get implicit; plain `ftps://host` or
    /// explicit port 21 gets AUTH TLS.
    static func tlsMode(for connection: ServerConnection) -> FTPClientCurl.TLSMode {
        switch connection.networkProtocol {
        case .sftp: return .none
        case .ftp: return .none
        case .ftps: return connection.port == 990 ? .implicit : .explicit
        }
    }
}
