import XCTest
import os
@testable import MoorCore

/// PipelinedReader, AsyncFIFOLock, OperationWatchdog and DeadlineRace.
final class RemoteSupportTests: XCTestCase {
    // MARK: - PipelinedReader

    /// A fake remote file. `maxReply` caps every reply (forcing short
    /// reads); `growBy` appends bytes the first time EOF is reached.
    private final class FakeFile: Sendable {
        private struct State {
            var bytes: Data
            var growBy: Data?
            var reads: [(UInt64, UInt32)] = []
            var maxInFlight = 0
            var inFlight = 0
        }
        private let state: OSAllocatedUnfairLock<State>
        let maxReply: Int?
        let jitter: Bool

        init(_ bytes: Data, maxReply: Int? = nil, growBy: Data? = nil, jitter: Bool = false) {
            state = OSAllocatedUnfairLock(uncheckedState: State(bytes: bytes, growBy: growBy))
            self.maxReply = maxReply
            self.jitter = jitter
        }

        var reads: Int { state.withLockUnchecked { $0.reads.count } }
        var maxInFlight: Int { state.withLockUnchecked { $0.maxInFlight } }

        func read(_ offset: UInt64, _ length: UInt32) async throws -> Data {
            state.withLockUnchecked {
                $0.reads.append((offset, length))
                $0.inFlight += 1
                $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
            }
            if jitter { try await Task.sleep(for: .microseconds(Int.random(in: 0...2000))) }
            return state.withLockUnchecked { s in
                s.inFlight -= 1
                if offset >= UInt64(s.bytes.count), let grow = s.growBy {
                    s.bytes.append(grow)
                    s.growBy = nil
                }
                guard offset < UInt64(s.bytes.count) else { return Data() }
                var end = min(UInt64(s.bytes.count), offset + UInt64(length))
                if let cap = maxReply { end = min(end, offset + UInt64(cap)) }
                return s.bytes.subdata(in: Int(offset)..<Int(end))
            }
        }
    }

    private func randomData(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    private func readAll(_ file: FakeFile, expected: UInt64?, chunk: Int = 1000, depth: Int = 4) async throws -> Data {
        var out = Data()
        let reader = PipelinedReader(chunkSize: chunk, depth: depth)
        let total = try await reader.run(expectedSize: expected, read: { try await file.read($0, $1) }, deliver: { out.append($0) })
        XCTAssertEqual(total, UInt64(out.count))
        return out
    }

    func testReadsWholeFileInOrder() async throws {
        let bytes = randomData(10_500)
        let file = FakeFile(bytes, jitter: true)
        let out = try await readAll(file, expected: UInt64(bytes.count))
        XCTAssertEqual(out, bytes)
        XCTAssertGreaterThan(file.maxInFlight, 1, "reads were pipelined")
        XCTAssertLessThanOrEqual(file.maxInFlight, 4)
    }

    func testExactMultipleAndEmptyFile() async throws {
        let bytes = randomData(4000)
        let awaited1 = try await readAll(FakeFile(bytes), expected: 4000)
        XCTAssertEqual(awaited1, bytes)
        let awaited2 = try await readAll(FakeFile(Data()), expected: 0)
        XCTAssertEqual(awaited2, Data())
        let awaited3 = try await readAll(FakeFile(Data()), expected: nil)
        XCTAssertEqual(awaited3, Data())
    }

    func testShortRepliesAreFilled() async throws {
        let bytes = randomData(9_999)
        let out = try await readAll(FakeFile(bytes, maxReply: 333, jitter: true), expected: UInt64(bytes.count))
        XCTAssertEqual(out, bytes)
    }

    func testUnknownSizeReadsToEOF() async throws {
        let bytes = randomData(7_777)
        let awaited4 = try await readAll(FakeFile(bytes, jitter: true), expected: nil)
        XCTAssertEqual(awaited4, bytes)
    }

    func testFileThatShrankStopsAtEOF() async throws {
        let bytes = randomData(2_500)
        let awaited5 = try await readAll(FakeFile(bytes), expected: 10_000)
        XCTAssertEqual(awaited5, bytes)
    }

    func testFileThatGrewIsReadToTheRealEnd() async throws {
        let bytes = randomData(3_000)
        let extra = randomData(2_345)
        let out = try await readAll(FakeFile(bytes, growBy: extra), expected: 3_000)
        XCTAssertEqual(out, bytes + extra)
    }

    func testReadErrorPropagates() async throws {
        struct Boom: Error {}
        let reader = PipelinedReader(chunkSize: 10, depth: 3)
        do {
            try await reader.run(expectedSize: 100, read: { offset, _ in
                if offset == 30 { throw Boom() }
                return Data(count: 10)
            }, deliver: { _ in })
            XCTFail("expected an error")
        } catch is Boom {
        }
    }

    // MARK: - AsyncFIFOLock

    func testFIFOLockGrantsInArrivalOrder() async throws {
        let lock = AsyncFIFOLock()
        let order = OSAllocatedUnfairLock<[Int]>(initialState: [])
        try await lock.acquire()
        var tasks: [Task<Void, Error>] = []
        for i in 0..<5 {
            tasks.append(Task {
                try await lock.acquire()
                order.withLock { $0.append(i) }
                lock.release()
            })
            // Let each waiter enqueue before the next starts.
            while lock.waiterCount < i + 1 { try await Task.sleep(for: .milliseconds(1)) }
        }
        lock.release()
        for task in tasks { try await task.value }
        XCTAssertEqual(order.withLock { $0 }, [0, 1, 2, 3, 4])
    }

    func testFIFOLockWaitIsCancellable() async throws {
        let lock = AsyncFIFOLock()
        try await lock.acquire()
        let waiter = Task { try await lock.acquire() }
        while lock.waiterCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(lock.waiterCount, 0)
        lock.release()
        try await lock.acquire() // still usable
        lock.release()
    }

    // MARK: - OperationWatchdog

    func testWatchdogTripsAfterIdleLimit() async throws {
        let tripped = OSAllocatedUnfairLock(initialState: 0)
        let watchdog = OperationWatchdog(limit: .milliseconds(100)) { tripped.withLock { $0 += 1 } }
        watchdog.start()
        defer { watchdog.stop() }
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(40))
            watchdog.progressed()
        }
        XCTAssertEqual(watchdog.trip, .none, "progress keeps it alive")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(watchdog.trip, .timedOut)
        XCTAssertEqual(tripped.withLock { $0 }, 1)
    }

    func testWatchdogCancelTripsOnceAndStopPreventsTimeout() async throws {
        let tripped = OSAllocatedUnfairLock(initialState: 0)
        let watchdog = OperationWatchdog(limit: .milliseconds(50)) { tripped.withLock { $0 += 1 } }
        watchdog.start()
        watchdog.cancel()
        watchdog.cancel()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(watchdog.trip, .cancelled)
        XCTAssertEqual(tripped.withLock { $0 }, 1)
        watchdog.stop()

        let quiet = OperationWatchdog(limit: .milliseconds(30)) { tripped.withLock { $0 += 1 } }
        quiet.start()
        quiet.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(quiet.trip, .none)
    }

    // MARK: - DeadlineRace

    func testDeadlineRaceTimesOutAndHandsOverLateValue() async throws {
        let abandoned = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let slow = Task<Int, Error> {
            try? await Task.sleep(for: .milliseconds(200))
            return 42
        }
        await assertThrows(.unreachable("late")) {
            try await DeadlineRace.value(of: slow, limit: .milliseconds(50), timeoutError: .unreachable("late")) { value in
                abandoned.withLock { $0 = value }
            }
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(abandoned.withLock { $0 }, 42)
    }

    func testDeadlineRaceReturnsValueAndHonoursCancellation() async throws {
        let fast = Task<Int, Error> { 7 }
        let value = try await DeadlineRace.value(of: fast, limit: .seconds(5), timeoutError: .cancelled) { _ in }
        XCTAssertEqual(value, 7)

        let never = Task<Int, Error> {
            try await Task.sleep(for: .seconds(30))
            return 0
        }
        let waiter = Task {
            try await DeadlineRace.value(of: never, limit: nil, timeoutError: .cancelled, cancelTaskOnGiveUp: false) { _ in }
        }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await assertThrows(.cancelled) { try await waiter.value }
        XCTAssertFalse(never.isCancelled, "shared task left running")
        never.cancel()
    }
}
