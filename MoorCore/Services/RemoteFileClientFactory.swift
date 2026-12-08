import Foundation

/// Builds the clients the app's features use, and runs Test Connection.
/// The File Provider extension uses `RemoteFileSystems.make` directly.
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

    /// A client for one feature run (a scan, an install, the config
    /// editor). It runs on the v2 remote layer — a session pool for SFTP,
    /// `FTPFileSystem` for FTP — so it gets deadlines, reconnects, atomic
    /// uploads and bounded concurrency. `disconnect()` closes its sessions.
    public static func make(
        connection: ServerConnection,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore()
    ) throws -> any RemoteFileClient {
        let fileSystem = try RemoteFileSystems.make(
            connection: connection,
            credentials: { credentials },
            knownHosts: knownHosts
        )
        return RemoteFileSystemClient(fileSystem: fileSystem, onDisconnect: { await fileSystem.shutdown() })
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
