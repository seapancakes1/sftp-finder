import Foundation

extension FTPFileSystem {
    /// Builds the file system for a saved FTP or FTPS connection. FTPS on
    /// port 990 is implicit TLS; on any other port it is explicit AUTH TLS,
    /// as in v1.
    public init(connection: ServerConnection, credentials: ResolvedCredentials) throws {
        guard case .password(let password) = credentials else {
            throw RemoteError.authenticationFailed("FTP servers need a password.")
        }
        let tls: FTPTLSMode
        switch connection.networkProtocol {
        case .ftp: tls = .none
        case .ftps: tls = connection.port == 990 ? .implicit : .explicit
        case .sftp: throw RemoteError.other("Not an FTP connection.")
        }
        self.init(host: connection.host, port: connection.port, username: connection.username, password: password, tls: tls)
    }
}
