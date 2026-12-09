import Foundation

/// Reads a remote file with several requests outstanding and hands the
/// bytes to `deliver` strictly in file order.
///
/// SFTP lets a client issue many READs on one handle before the first reply
/// arrives; with one request at a time throughput is one chunk per round
/// trip. Replies can arrive in any order and any READ may return fewer bytes
/// than asked for (servers may cap a reply, and the last chunk is short).
/// This type handles both:
/// - a short reply at offset `o` schedules a gap read for the missing tail,
///   so later chunks that already arrived stay valid;
/// - an empty reply at `o` marks end of file at `o`; the transfer completes
///   once every byte before the earliest end-of-file offset is delivered.
///
/// `expectedSize` (from a stat) stops sequential reads at the known end so
/// no requests are wasted past it; one probe read at the end confirms EOF.
/// If the probe returns data the file grew, and reading continues
/// pipelined until a real EOF.
struct PipelinedReader: Sendable {
    let chunkSize: Int
    let depth: Int

    init(chunkSize: Int, depth: Int) {
        self.chunkSize = max(1, chunkSize)
        self.depth = max(1, depth)
    }

    /// - Parameters:
    ///   - read: Reads up to `length` bytes at `offset`; returns empty data at EOF.
    ///     Called concurrently from child tasks.
    ///   - readCompleted: Called (in the caller's task) whenever any read
    ///     returns, data or not. Used to feed an idle watchdog.
    ///   - deliver: Receives consecutive chunks in order, in the caller's task.
    /// - Returns: Total bytes delivered.
    @discardableResult
    func run(
        expectedSize: UInt64?,
        read: @escaping @Sendable (_ offset: UInt64, _ length: UInt32) async throws -> Data,
        readCompleted: () -> Void = {},
        deliver: (Data) throws -> Void
    ) async throws -> UInt64 {
        struct Completion: Sendable {
            let offset: UInt64
            let requested: UInt32
            let data: Data
        }

        return try await withThrowingTaskGroup(of: Completion.self) { group in
            var nextWrite: UInt64 = 0
            var nextIssue: UInt64 = 0
            var expected = expectedSize
            var eofAt: UInt64?
            var inFlight = 0
            var ready: [UInt64: Data] = [:]
            var gaps: [(offset: UInt64, length: UInt32)] = []
            let chunk = UInt32(clamping: chunkSize)

            func issue(_ offset: UInt64, _ length: UInt32) {
                inFlight += 1
                group.addTask {
                    Completion(offset: offset, requested: length, data: try await read(offset, length))
                }
            }

            while true {
                // 1. Top up the pipeline: gap fills first, then sequential reads.
                while inFlight < depth {
                    if let gapIndex = gaps.indices.first {
                        let gap = gaps.remove(at: gapIndex)
                        if let eofAt, gap.offset >= eofAt { continue }
                        issue(gap.offset, gap.length)
                        continue
                    }
                    if let eofAt, nextIssue >= eofAt { break }
                    if let expected, nextIssue >= expected {
                        // Past the size we were told: probe one read at a
                        // time, and only once everything before it is in.
                        guard nextIssue == nextWrite, inFlight == 0 else { break }
                    }
                    issue(nextIssue, chunk)
                    nextIssue += UInt64(chunk)
                }

                // 2. Done when everything up to the end of file is delivered.
                if let eofAt, nextWrite >= eofAt {
                    group.cancelAll()
                    return nextWrite
                }

                guard let completion = try await group.next() else {
                    // Nothing in flight and nothing to issue, yet not at
                    // EOF. Unreachable if the bookkeeping is right; fail
                    // instead of spinning.
                    throw RemoteError.other("Download stalled at byte \(nextWrite)")
                }
                inFlight -= 1
                readCompleted()

                let count = UInt64(completion.data.count)
                if count == 0 {
                    eofAt = min(eofAt ?? completion.offset, completion.offset)
                } else {
                    if let known = expected, completion.offset + count > known {
                        expected = nil // the file grew; read on until a real EOF
                    }
                    ready[completion.offset] = completion.data
                    if count < UInt64(completion.requested) {
                        gaps.append((completion.offset + count, completion.requested - UInt32(count)))
                    }
                }

                // 3. Deliver whatever is now contiguous.
                while let data = ready.removeValue(forKey: nextWrite) {
                    try deliver(data)
                    nextWrite += UInt64(data.count)
                }
            }
        }
    }
}
