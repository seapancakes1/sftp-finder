import Foundation
import CryptoKit

/// Streaming SHA-512 verifier for downloaded mod files. Reads the file in
/// 64 KB chunks so a 50 MB jar doesn't balloon peak RAM.
///
/// The `.mrpack` spec requires each file entry to carry a `sha512` hash. We
/// never trust a download without verifying — hash mismatch = discard + mark
/// failed, install continues with the remaining files.
public enum HashVerifier {
    /// Returns the lowercase hex-encoded SHA-512 of the file at `url`.
    public static func sha512Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA512()
        let chunkSize = 64 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies the file at `url` matches the expected SHA-512 hex digest.
    /// Comparison is case-insensitive.
    public static func verifySHA512(of url: URL, matches expected: String) throws -> Bool {
        let actual = try sha512Hex(of: url)
        return actual.lowercased() == expected.lowercased()
    }
}
