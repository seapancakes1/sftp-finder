import XCTest
import NIOCore
@testable import MoorCore

final class RetryTests: XCTestCase {
    struct TransientError: Error { let attempt: Int }
    struct AuthError: Error {
        var localizedDescription: String { "Authentication failed" }
    }

    func testSucceedsOnFirstAttempt() async throws {
        var attempts = 0
        let result: Int = try await Retry.withExponentialBackoff(maxAttempts: 3, initialDelay: .milliseconds(1)) {
            attempts += 1
            return 42
        }
        XCTAssertEqual(result, 42)
        XCTAssertEqual(attempts, 1)
    }

    func testRetriesTransientThenSucceeds() async throws {
        let counter = Counter()
        let result: Int = try await Retry.withExponentialBackoff(maxAttempts: 4, initialDelay: .milliseconds(1)) {
            let n = await counter.increment()
            if n < 3 { throw TransientError(attempt: n) }
            return n
        }
        XCTAssertEqual(result, 3)
        await XCTAssertAsync(await counter.value, 3)
    }

    func testExhaustsAttemptsAndRethrows() async {
        let counter = Counter()
        do {
            _ = try await Retry.withExponentialBackoff(maxAttempts: 3, initialDelay: .milliseconds(1)) {
                let n = await counter.increment()
                throw TransientError(attempt: n)
            }
            XCTFail("expected throw")
        } catch {
            let count = await counter.value
            XCTAssertEqual(count, 3)
        }
    }

    func testDoesNotRetryAuthFailure() async {
        let counter = Counter()
        // An NSError in the auth domain should be treated as permanent.
        let permanent = NSError(
            domain: "ssh",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "authentication failed"]
        )
        do {
            _ = try await Retry.withExponentialBackoff(maxAttempts: 5, initialDelay: .milliseconds(1)) {
                _ = await counter.increment()
                throw permanent
            }
            XCTFail("expected throw")
        } catch {
            let count = await counter.value
            XCTAssertEqual(count, 1, "Auth error should not retry")
        }
    }

    func testDoesNotRetryHostKeyMismatch() async {
        let counter = Counter()
        let mismatch = HostKeyMismatchError(
            connectionID: UUID(),
            expected: KnownHost(connectionID: UUID(), fingerprintSHA256: "old",
                                algorithm: "ssh-ed25519", host: "h", port: 22),
            actual: HostKeyFingerprint(algorithm: "ssh-ed25519", sha256: "new")
        )
        do {
            _ = try await Retry.withExponentialBackoff(maxAttempts: 5, initialDelay: .milliseconds(1)) {
                _ = await counter.increment()
                throw mismatch
            }
            XCTFail("expected throw")
        } catch {
            let count = await counter.value
            XCTAssertEqual(count, 1, "Host key mismatch should never retry")
        }
    }
}

private actor Counter {
    private(set) var value: Int = 0
    func increment() -> Int { value += 1; return value }
}

private func XCTAssertAsync<T: Equatable>(_ lhs: @autoclosure () async -> T, _ rhs: T, file: StaticString = #file, line: UInt = #line) async {
    let v = await lhs()
    XCTAssertEqual(v, rhs, file: file, line: line)
}
