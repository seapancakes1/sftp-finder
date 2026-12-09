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
    /// True when this connect was the first for this connection UUID and the
    /// host key has just been persisted to the known-hosts store.
    public let trustedOnFirstUse: Bool
}

public actor SFTPClientCitadel: RemoteFileClient {
    private let connectionID: UUID
    private let host: String
    private let port: Int
    private let username: String
    private let resolvedCredentials: ResolvedCredentials
    private let knownHosts: KnownHostStore

    private var sshClient: SSHClient?
    private var sftpClient: Citadel.SFTPClient?
    private var lastFingerprint: HostKeyFingerprint?

    public init(
        connectionID: UUID,
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore()
    ) {
        self.connectionID = connectionID
        self.host = host
        self.port = port
        self.username = username
        self.resolvedCredentials = credentials
        self.knownHosts = knownHosts
    }

    public var fingerprint: HostKeyFingerprint? { lastFingerprint }

    /// Establishes the SSH + SFTP session. Applies our known-host policy:
    /// - unknown host → TOFU-accept, persist on success
    /// - matching host → accept
    /// - mismatched host → throw HostKeyMismatchError (never auto-accept)
    /// Retries transient network/timeout failures with exponential backoff; does
    /// not retry auth failures or host-key mismatches.
    public func connect() async throws {
        if sshClient != nil { return }
        try await Retry.withExponentialBackoff(maxAttempts: 3, initialDelay: .seconds(1)) {
            try await self.connectOnce()
        }
    }

    private func connectOnce() async throws {
        let validator = HostKeyValidator(store: knownHosts, connectionID: connectionID, host: host, port: port)
        let auth = try SSHAuthBuilder.buildMethod(username: username, resolved: resolvedCredentials)
        let settings = SSHClientSettings(
            host: host,
            port: port,
            authenticationMethod: { auth },
            hostKeyValidator: .custom(validator)
        )
        let client = try await SSHClient.connect(to: settings)
        let sftp = try await client.openSFTP()
        self.sshClient = client
        self.sftpClient = sftp
        self.lastFingerprint = validator.capturedFingerprint
        validator.persistIfNeeded()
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

    /// Connects, captures the fingerprint, and disconnects. Used by the Test
    /// Connection button. Persists the host key on a first-time success so
    /// later connects (from the extension or elsewhere) auto-verify.
    public static func testConnection(
        connectionID: UUID,
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore()
    ) async throws -> ConnectionTestResult {
        let priorHost = try knownHosts.host(for: connectionID)
        let client = SFTPClientCitadel(
            connectionID: connectionID,
            host: host,
            port: port,
            username: username,
            credentials: credentials,
            knownHosts: knownHosts
        )
        try await client.connect()
        let fingerprint = await client.fingerprint
        await client.disconnect()
        return ConnectionTestResult(
            fingerprint: fingerprint,
            serverBanner: nil,
            trustedOnFirstUse: priorHost == nil
        )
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

    // MARK: - Streaming reads

    /// Real chunked SFTP reads — yields each `file.read(from:length:)`
    /// result without writing anything to local disk. Peak memory is one
    /// chunk. The nonisolated surface spins up a Task that calls the
    /// actor-isolated `performStreamRead` for the actual I/O.
    public nonisolated func readChunks(
        at path: String,
        chunkSize: Int
    ) -> AsyncThrowingStream<Data, Error> {
        readChunks(at: path, fromOffset: 0, chunkSize: chunkSize)
    }

    /// Offset-aware chunked read — starts at `fromOffset` bytes into
    /// the file. Used by the M9 log viewer to tail the last N bytes of
    /// a potentially-large `latest.log` without pulling the whole thing.
    public nonisolated func readChunks(
        at path: String,
        fromOffset: UInt64,
        chunkSize: Int
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.performStreamRead(
                        path: path,
                        startOffset: fromOffset,
                        chunkSize: chunkSize
                    ) { data in
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func performStreamRead(
        path: String,
        startOffset: UInt64 = 0,
        chunkSize: Int,
        yield: @Sendable @escaping (Data) -> Void
    ) async throws {
        guard let sftp = sftpClient else { throw SFTPError.notConnected }
        let length = UInt32(max(1, chunkSize))
        try await sftp.withFile(filePath: path, flags: .read) { file in
            var offset: UInt64 = startOffset
            while true {
                try Task.checkCancellation()
                let buffer = try await file.read(from: offset, length: length)
                let readBytes = buffer.readableBytes
                if readBytes == 0 { break }
                let data = Data(buffer.readableBytesView)
                yield(data)
                offset += UInt64(readBytes)
            }
        }
    }
}
