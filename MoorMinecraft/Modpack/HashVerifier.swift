import Foundation
import CryptoKit

/// Streaming SHA-1 / SHA-512 hashers for jar files. Reads in 64 KB chunks so
/// a 50 MB jar doesn't balloon peak RAM.
///
/// - SHA-512 is what the `.mrpack` spec requires for download integrity; M3's
///   installer refuses to keep any file whose hash doesn't match.
/// - SHA-1 is what the Modrinth `/version_file/{hash}` endpoint keys on, and
///   is what the curated `ClientOnlyModEntry.knownSHA1Hashes` lookup uses.
public enum HashVerifier {
    /// Returns the lowercase hex-encoded SHA-512 of the file at `url`.
    public static func sha512Hex(of url: URL) throws -> String {
        try streamHex(of: url, using: SHA512.self)
    }

    /// Verifies the file at `url` matches the expected SHA-512 hex digest.
    /// Comparison is case-insensitive.
    public static func verifySHA512(of url: URL, matches expected: String) throws -> Bool {
        let actual = try sha512Hex(of: url)
        return actual.lowercased() == expected.lowercased()
    }

    /// Returns the lowercase hex-encoded SHA-1 of the file at `url`.
    /// `Insecure.SHA1` per CryptoKit — name reflects that SHA-1 isn't
    /// cryptographically sound; for our use (matching Modrinth's file index,
    /// which also uses SHA-1), the weakness doesn't matter.
    public static func sha1Hex(of url: URL) throws -> String {
        try streamHex(of: url, using: Insecure.SHA1.self)
    }

    public static func verifySHA1(of url: URL, matches expected: String) throws -> Bool {
        let actual = try sha1Hex(of: url)
        return actual.lowercased() == expected.lowercased()
    }

    /// Streaming SHA-1 — consumes an `AsyncThrowingStream<Data, Error>`
    /// (typically from `RemoteFileClient.readChunks(at:chunkSize:)`) and
    /// returns the lowercase hex digest. No local disk touched.
    public static func sha1HexStreaming(
        chunks: AsyncThrowingStream<Data, Error>
    ) async throws -> String {
        var hasher = Insecure.SHA1()
        for try await chunk in chunks {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Streaming helper

    private static func streamHex<H: HashFunction>(of url: URL, using _: H.Type) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = H()
        let chunkSize = 64 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
