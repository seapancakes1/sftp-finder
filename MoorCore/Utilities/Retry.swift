import Foundation
import NIOCore

public enum Retry {
    /// Executes `operation`, retrying on transient failures with exponential
    /// backoff. Does not retry on auth failures, host-key mismatches, or
    /// cancellation — those indicate the user/admin needs to intervene.
    ///
    /// Attempts `maxAttempts` times total; delay starts at `initialDelay` and
    /// doubles each retry. Jitter is deliberately omitted — for user-triggered
    /// operations the delays are small enough that jitter just slows the happy
    /// path without meaningfully spreading load.
    public static func withExponentialBackoff<T: Sendable>(
        maxAttempts: Int = 3,
        initialDelay: TimeAmount = .seconds(1),
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        precondition(maxAttempts >= 1)
        var attempt = 0
        var delay = initialDelay
        while true {
            attempt += 1
            do {
                return try await operation()
            } catch {
                if attempt >= maxAttempts || !isTransient(error) {
                    throw error
                }
                MoorLog.sftp.info("Retry: attempt \(attempt, privacy: .public) failed, retrying after \(delay.nanoseconds / 1_000_000_000, privacy: .public)s — \(String(describing: error), privacy: .public)")
                try await sleep(delay)
                delay = TimeAmount.nanoseconds(delay.nanoseconds * 2)
            }
        }
    }

    /// Auth failures, host-key mismatches, and cancellations are permanent —
    /// retrying them either wastes time or ignores a security signal. Everything
    /// else we assume might be transient network weather.
    public static func isTransient(_ error: Error) -> Bool {
        if error is HostKeyMismatchError { return false }
        if error is CancellationError { return false }
        // Curl errors: classify by numeric code rather than string parsing.
        if let ftp = error as? FTPError {
            return ftp.isTransientCurlError
        }
        let description = String(describing: error).lowercased()
        if description.contains("authentication") || description.contains("auth-fail") ||
            description.contains("wrong passphrase") || description.contains("permission denied") {
            return false
        }
        if description.contains("nxdomain") || description.contains("no such host") ||
            description.contains("name not resolved") {
            // DNS failures are typically sticky within a run — don't retry.
            return false
        }
        return true
    }

    private static func sleep(_ amount: TimeAmount) async throws {
        try await Task.sleep(nanoseconds: UInt64(amount.nanoseconds))
    }
}
