import Foundation
import CLibcurl

/// libcurl-backed FTP / FTPS client. Conforms to `RemoteFileClient` so it's
/// interchangeable with `SFTPClientCitadel` behind `RemoteFileClientFactory`.
///
/// v1 design notes:
/// - One `CurlEasyHandle` per operation. No connection reuse across ops.
///   libcurl connection reuse via `curl_multi` + a shared easy handle would
///   save ~300–500 ms per op (TLS handshake) but adds complexity; revisit
///   if Finder burst-enumeration latency is a problem in practice.
/// - Passive mode only (`CURLOPT_FTP_USE_EPSV`). Active mode breaks behind
///   NAT and inside the macOS network sandbox.
/// - FTPS: explicit AUTH TLS on `ftp://` scheme for port != 990,
///   implicit TLS on `ftps://` scheme for port == 990. Picked by the factory.
/// - TLS trust: system CA roots only (`CURLOPT_SSL_VERIFYPEER`/`VERIFYHOST`).
///   Per-server cert pinning is a Phase 6c item.
/// - Upload/download are buffered in memory for v1 — matches how
///   `SFTPClientCitadel` handles it, and the File Provider extension streams
///   via on-disk temp files anyway.
public actor FTPClientCurl: RemoteFileClient {
    public enum TLSMode: Sendable, Equatable {
        case none
        case explicit  // AUTH TLS over ftp://
        case implicit  // ftps:// (port 990 by convention)
    }

    private let connectionID: UUID
    private let host: String
    private let port: Int
    private let username: String
    private let password: String
    private let tlsMode: TLSMode
    private var connected = false

    public init(
        connectionID: UUID,
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials,
        tlsMode: TLSMode
    ) {
        self.connectionID = connectionID
        self.host = host
        self.port = port
        self.username = username
        self.tlsMode = tlsMode
        switch credentials {
        case .password(let pw): self.password = pw
        case .privateKey, .privateKeyMaterial:
            // RemoteFileClientFactory should never route private-key creds to
            // FTP; the form gates this. If we ever get here, empty-password
            // will deterministically fail auth at the server with a clean
            // error surface.
            self.password = ""
        }
    }

    // MARK: - RemoteFileClient

    public func connect() async throws {
        if connected { return }
        // Cheap round-trip: list the root. Fails early on auth / TLS / DNS.
        _ = try await listDirectory(at: "/")
        connected = true
    }

    public func disconnect() async {
        connected = false
    }

    public func listDirectory(at path: String) async throws -> [RemoteFile] {
        let handle = try makeHandle(urlPath: ensureTrailingSlash(path))
        try handle.captureResponseBody()
        let raw = try await handle.perform()
        let text = String(decoding: raw, as: UTF8.self)
        return FTPListParser.parseUnixListing(text, parentPath: path)
    }

    public func downloadFile(at remotePath: String, to localURL: URL) async throws {
        let handle = try makeHandle(urlPath: remotePath)
        try handle.captureResponseBody()
        let data = try await handle.perform()
        try data.write(to: localURL, options: .atomic)
    }

    public func uploadFile(at localURL: URL, to remotePath: String) async throws {
        let handle = try makeHandle(urlPath: remotePath)
        // Create missing intermediate dirs — matches SFTPClient semantics
        // where Finder expects a successful create-or-overwrite.
        try handle.setOption(CURLOPT_FTP_CREATE_MISSING_DIRS, 1)
        let data = try Data(contentsOf: localURL)
        try handle.sendBody(data)
        _ = try await handle.perform()
    }

    public func createDirectory(at path: String) async throws {
        // Use a no-op URL (the parent directory) and issue MKD as a QUOTE
        // command. Relative paths work for MKD, so send the basename; if
        // that's fragile we can quote the absolute path.
        let parent = parentOf(path)
        let handle = try makeHandle(urlPath: ensureTrailingSlash(parent))
        try handle.setQuote(CURLOPT_POSTQUOTE, commands: ["MKD \(path)"])
        // No listing body needed.
        _ = try await handle.perform()
    }

    public func remove(at path: String) async throws {
        // Try DELE first (file); if that fails, try RMD (directory).
        let parent = parentOf(path)
        do {
            let handle = try makeHandle(urlPath: ensureTrailingSlash(parent))
            try handle.setQuote(CURLOPT_POSTQUOTE, commands: ["DELE \(path)"])
            _ = try await handle.perform()
        } catch {
            let handle = try makeHandle(urlPath: ensureTrailingSlash(parent))
            try handle.setQuote(CURLOPT_POSTQUOTE, commands: ["RMD \(path)"])
            _ = try await handle.perform()
        }
    }

    public func rename(from oldPath: String, to newPath: String) async throws {
        let parent = parentOf(oldPath)
        let handle = try makeHandle(urlPath: ensureTrailingSlash(parent))
        try handle.setQuote(CURLOPT_POSTQUOTE, commands: [
            "RNFR \(oldPath)",
            "RNTO \(newPath)"
        ])
        _ = try await handle.perform()
    }

    // MARK: - Test Connection

    public static func testConnection(
        connectionID: UUID,
        host: String,
        port: Int,
        username: String,
        credentials: ResolvedCredentials,
        tlsMode: TLSMode
    ) async throws -> ConnectionTestResult {
        let client = FTPClientCurl(
            connectionID: connectionID,
            host: host,
            port: port,
            username: username,
            credentials: credentials,
            tlsMode: tlsMode
        )
        try await client.connect()
        await client.disconnect()
        return ConnectionTestResult(
            fingerprint: nil,
            serverBanner: nil,
            trustedOnFirstUse: false
        )
    }

    // MARK: - Handle construction

    private func makeHandle(urlPath: String) throws -> CurlEasyHandle {
        let handle = try CurlEasyHandle()
        try handle.setOption(CURLOPT_URL, buildURL(path: urlPath))
        try handle.setOption(CURLOPT_PORT, port)
        try handle.setOption(CURLOPT_USERNAME, username)
        try handle.setOption(CURLOPT_PASSWORD, password)
        try handle.setOption(CURLOPT_FTP_USE_EPSV, true)
        try handle.setOption(CURLOPT_CONNECTTIMEOUT, 10)
        try handle.setOption(CURLOPT_TIMEOUT, 300)
        switch tlsMode {
        case .none:
            break
        case .explicit, .implicit:
            try handle.setOption(CURLOPT_USE_SSL, Int(CURLUSESSL_ALL.rawValue))
            try handle.setOption(CURLOPT_SSL_VERIFYPEER, true)
            try handle.setOption(CURLOPT_SSL_VERIFYHOST, 2)
        }
        return handle
    }

    private func buildURL(path: String) -> String {
        let scheme: String
        switch tlsMode {
        case .implicit: scheme = "ftps"
        case .none, .explicit: scheme = "ftp"
        }
        // Encode spaces etc. — CURL requires a valid URL but tolerates many
        // ASCII chars verbatim in FTP paths. The username/password go through
        // CURLOPT_USERNAME/PASSWORD rather than the URL.
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return "\(scheme)://\(host)\(encoded)"
    }

    private func ensureTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    private func parentOf(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let lastSlash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<lastSlash])
        return parent.isEmpty ? "/" : parent
    }
}
