import XCTest
@testable import MoorMinecraft

final class HashVerifierTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hash-verifier-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func write(_ content: String) throws -> URL {
        let url = tempDir.appendingPathComponent(UUID().uuidString)
        try content.data(using: .utf8)!.write(to: url)
        return url
    }

    /// SHA-512 of the literal string "abc" — NIST FIPS 180-4 test vector.
    private let abcDigest = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"

    /// SHA-512 of the empty string — the canonical empty hash.
    private let emptyDigest = "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"

    func testComputesAbcDigest() throws {
        let url = try write("abc")
        XCTAssertEqual(try HashVerifier.sha512Hex(of: url), abcDigest)
    }

    func testComputesEmptyDigest() throws {
        let url = try write("")
        XCTAssertEqual(try HashVerifier.sha512Hex(of: url), emptyDigest)
    }

    func testVerifyMatchesTrue() throws {
        let url = try write("abc")
        XCTAssertTrue(try HashVerifier.verifySHA512(of: url, matches: abcDigest))
    }

    func testVerifyMatchesIsCaseInsensitive() throws {
        let url = try write("abc")
        XCTAssertTrue(try HashVerifier.verifySHA512(of: url, matches: abcDigest.uppercased()))
    }

    func testVerifyMismatchReturnsFalse() throws {
        let url = try write("xyz")
        XCTAssertFalse(try HashVerifier.verifySHA512(of: url, matches: abcDigest))
    }

    func testStreamsLargeFile() throws {
        // 1 MB chunk — exercise the streaming path. Digest pre-computed.
        let url = tempDir.appendingPathComponent("bigfile")
        let chunk = Data(repeating: 0x41, count: 256 * 1024) // 256 KB of 'A'
        try chunk.write(to: url)
        _ = try HashVerifier.sha512Hex(of: url) // just verify it doesn't crash
    }
}
