import Foundation
@preconcurrency import Citadel
import NIOCore
import NIOSSH

public enum SFTPError: LocalizedError, Equatable {
    case notConnected
    case remote(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to the server."
        case .remote(let message): return message
        }
    }
}

public struct ConnectionTestResult: Sendable, Equatable {
    public let fingerprint: HostKeyFingerprint?
    public let serverBanner: String?
}

public actor SFTPClientCitadel: SFTPClient {
    private let host: String
    private let port: Int
    private let username: String
    private let resolvedCredentials: ResolvedCredentials

    private var sshClient: SSHClient?
    private var sftpClient: Citadel.SFTPClient?
    private var lastFingerprint: HostKeyFingerprint?

    public init(
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.resolvedCredentials = credentials
    }

    public var fingerprint: HostKeyFingerprint? { lastFingerprint }

    public func connect() async throws {
        if sshClient != nil { return }
        let capture = HostKeyCaptureDelegate()
        let auth = try SSHAuthBuilder.buildMethod(username: username, resolved: resolvedCredentials)

        let settings = SSHClientSettings(
            host: host,
            port: port,
            authenticationMethod: { auth },
            hostKeyValidator: .custom(capture)
        )
        let client = try await SSHClient.connect(to: settings)
        let sftp = try await client.openSFTP()
        self.sshClient = client
        self.sftpClient = sftp
        self.lastFingerprint = capture.capturedKey?.moorFingerprint()
        MoorLog.sftp.info("Connected to \(self.host, privacy: .public):\(self.port, privacy: .public)")
    }

    public func disconnect() async {
        if let sftp = sftpClient {
            try? await sftp.close()
        }
        if let ssh = sshClient {
            try? await ssh.close()
        }
        sftpClient = nil
        sshClient = nil
    }

    /// Connects, captures the fingerprint, and disconnects. Used by the Test Connection button.
    public static func testConnection(
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials
    ) async throws -> ConnectionTestResult {
        let client = SFTPClientCitadel(host: host, port: port, username: username, credentials: credentials)
        try await client.connect()
        let fingerprint = await client.fingerprint
        await client.disconnect()
        return ConnectionTestResult(fingerprint: fingerprint, serverBanner: nil)
    }

    public func listDirectory(at path: String) async throws -> [RemoteFile] {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        let entries = try await sftp.listDirectory(atPath: path)
        return entries.flatMap { name -> [RemoteFile] in
            name.components.compactMap { component in
                let filename = component.filename
                if filename == "." || filename == ".." { return nil }
                let attrs = component.attributes
                // POSIX file-type bits are in the top nibble; 0o040000 == S_IFDIR. Fall back
                // to parsing the longname's first character (the `d` in `drwxr-xr-x`).
                let isDir: Bool = {
                    if let perms = attrs.permissions {
                        return (perms & 0o170000) == 0o040000
                    }
                    return component.longname.first == "d"
                }()
                return RemoteFile(
                    path: path.hasSuffix("/") ? path + filename : path + "/" + filename,
                    name: filename,
                    size: Int64(attrs.size ?? 0),
                    modifiedAt: attrs.accessModificationTime?.modificationTime,
                    isDirectory: isDir,
                    permissions: attrs.permissions.map { UInt16($0 & 0o777) }
                )
            }
        }
    }

    public func downloadFile(at remotePath: String, to localURL: URL) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        try await sftp.withFile(filePath: remotePath, flags: .read) { file in
            let buffer = try await file.readAll()
            let data = Data(buffer.readableBytesView)
            try data.write(to: localURL, options: .atomic)
        }
    }

    public func uploadFile(at localURL: URL, to remotePath: String) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        let data = try Data(contentsOf: localURL)
        let buffer: ByteBuffer = {
            var b = ByteBufferAllocator().buffer(capacity: data.count)
            b.writeBytes(data)
            return b
        }()
        try await sftp.withFile(filePath: remotePath, flags: [.write, .create, .truncate]) { file in
            try await file.write(buffer, at: 0)
        }
    }

    public func createDirectory(at path: String) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        try await sftp.createDirectory(atPath: path)
    }

    public func remove(at path: String) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        // Try as file first; fall through to rmdir on "not a file" errors.
        do {
            try await sftp.remove(at: path)
        } catch {
            try await sftp.rmdir(at: path)
        }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        try await sftp.rename(at: oldPath, to: newPath)
    }
}
