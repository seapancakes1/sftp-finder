import XCTest
@testable import MoorMinecraft

final class HashVerifierSHA1Tests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sha1-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func write(_ content: String) throws -> URL {
        let url = tempDir.appendingPathComponent(UUID().uuidString)
        try Data(content.utf8).write(to: url)
        return url
    }

    /// SHA-1 of "abc" — RFC 3174 test vector.
    private let abcDigest = "a9993e364706816aba3e25717850c26c9cd0d89d"
    /// SHA-1 of the empty string — the canonical empty hash.
    private let emptyDigest = "da39a3ee5e6b4b0d3255bfef95601890afd80709"

    func testAbcDigest() throws {
        let url = try write("abc")
        XCTAssertEqual(try HashVerifier.sha1Hex(of: url), abcDigest)
    }

    func testEmptyDigest() throws {
        let url = try write("")
        XCTAssertEqual(try HashVerifier.sha1Hex(of: url), emptyDigest)
    }

    func testVerifyMatchIsCaseInsensitive() throws {
        let url = try write("abc")
        XCTAssertTrue(try HashVerifier.verifySHA1(of: url, matches: abcDigest.uppercased()))
    }

    func testVerifyMismatch() throws {
        let url = try write("xyz")
        XCTAssertFalse(try HashVerifier.verifySHA1(of: url, matches: abcDigest))
    }
}
