import XCTest
import os
@testable import MoorCore

final class RemoteSessionPoolTests: XCTestCase {
    private var server: InMemoryRemoteFileSystem!
    private var factory: FakeSessionFactory!
    private var clock: TestClock!
    private var healthLog: OSAllocatedUnfairLock<[ConnectionHealth]>!
    private var credentialCalls: OSAllocatedUnfairLock<Int>!

    override func setUp() {
        super.setUp()
        server = InMemoryRemoteFileSystem()
        factory = FakeSessionFactory(server: server)
        clock = TestClock()
        healthLog = OSAllocatedUnfairLock(initialState: [])
        credentialCalls = OSAllocatedUnfairLock(initialState: 0)
    }

    private func makePool(maxTransferSessions: Int = 2) -> RemoteSessionPool {
        let log = healthLog!
        let calls = credentialCalls!
        return RemoteSessionPool(
            factory: factory,
            credentials: {
                calls.withLock { $0 += 1 }
                return .password("pw")
            },
            configuration: .init(maxTransferSessions: maxTransferSessions),
            now: clock.provider,
            onHealthChange: { health in log.withLock { $0.append(health) } }
        )
    }

    private var healthCases: [String] {
        healthLog.withLock { $0.map { health in
            switch health {
            case .unknown: return "unknown"
            case .online: return "online"
            case .offline: return "offline"
            case .authFailed: return "authFailed"
            case .hostKeyMismatch: return "hostKeyMismatch"
            }
        } }
    }

    // MARK: - Reconnect and retry

    func testReconnectsAfterSessionDies() async throws {
        let pool = makePool()
        server.serverMakeDirectory("/a")
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 1)
        factory.sessions[0].kill()
        let items = try await pool.list("/")
        XCTAssertEqual(items.map(\.name), ["a"])
        XCTAssertEqual(factory.connectCount, 2)
        XCTAssertEqual(credentialCalls.withLock { $0 }, 2, "credentials are fetched on every connect")
    }

    func testIdempotentOpsRetryOnceOnFreshSession() async throws {
        let pool = makePool()
        server.serverWrite("/f", contents: Data("hello".utf8))

        server.failNext(.list, with: .connectionLost("drop"))
        _ = try await pool.list("/")
        XCTAssertEqual(server.callCount(.list), 2)
        XCTAssertEqual(factory.connectCount, 2)

        server.failNext(.stat, with: .timedOut(operation: "stat"))
        let awaited1 = try await pool.stat("/f").size
        XCTAssertEqual(awaited1, 5)
        XCTAssertEqual(factory.connectCount, 3)

        server.failNext(.download, with: .connectionLost("drop"))
        let destination = makeLocalDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await pool.download("/f", to: destination, progress: nil)
        XCTAssertEqual(try Data(contentsOf: destination), Data("hello".utf8))
        XCTAssertEqual(server.callCount(.download), 2)

        server.failNext(.upload, with: .connectionLost("drop"))
        let source = try makeLocalFile(Data("new".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        try await pool.upload(from: source, to: "/g", progress: nil)
        XCTAssertEqual(server.contents(of: "/g"), Data("new".utf8))
        XCTAssertEqual(server.callCount(.upload), 2)
    }

    func testRetriesOnlyOnce() async throws {
        let pool = makePool()
        server.failNext(.list, with: .connectionLost("one"))
        server.failNext(.list, with: .connectionLost("two"))
        await assertThrows(.connectionLost("two")) { try await pool.list("/") }
        XCTAssertEqual(server.callCount(.list), 2)
        XCTAssertEqual(factory.connectCount, 2)
    }

    func testNonIdempotentOpsAreNeverRetried() async throws {
        let pool = makePool()
        server.serverWrite("/f", contents: Data())
        server.serverMakeDirectory("/d")

        server.failNext(.rename, with: .connectionLost("x"))
        await assertThrows(.connectionLost("x")) { try await pool.rename("/f", to: "/g") }
        XCTAssertEqual(server.callCount(.rename), 1)

        server.failNext(.createDirectory, with: .timedOut(operation: "mkdir"))
        await assertThrows(.timedOut(operation: "mkdir")) { try await pool.createDirectory("/e") }
        XCTAssertEqual(server.callCount(.createDirectory), 1)

        server.failNext(.removeFile, with: .connectionLost("x"))
        await assertThrows(.connectionLost("x")) { try await pool.removeFile("/f") }
        XCTAssertEqual(server.callCount(.removeFile), 1)

        server.failNext(.removeDirectory, with: .connectionLost("x"))
        await assertThrows(.connectionLost("x")) { try await pool.removeDirectory("/d") }
        XCTAssertEqual(server.callCount(.removeDirectory), 1)

        // removeRecursively's first step is a stat; it must not be retried either.
        server.failNext(.stat, with: .connectionLost("x"))
        await assertThrows(.connectionLost("x")) { try await pool.removeRecursively("/d") }
        XCTAssertEqual(server.callCount(.stat), 1)
        XCTAssertTrue(server.exists("/d"))
    }

    func testRequestsThatNeverReachedTheServerAreResent() async throws {
        let pool = makePool()
        server.serverWrite("/f", contents: Data())
        _ = try await pool.list("/")
        // The control session closed (say, a cancelled request ahead of
        // these had to abort it): a rename queued behind it was never sent,
        // so it goes out on a fresh session even though rename isn't
        // idempotent.
        factory.sessions[0].kill()
        try await pool.rename("/f", to: "/g")
        XCTAssertTrue(server.exists("/g"))
        XCTAssertEqual(server.callCount(.rename), 1, "sent exactly once")
        XCTAssertEqual(factory.connectCount, 2)
    }

    func testNonSessionErrorsAreNotRetried() async throws {
        let pool = makePool()
        await assertThrows(.notFound(path: "/missing")) { try await pool.stat("/missing") }
        XCTAssertEqual(server.callCount(.stat), 1)
        XCTAssertEqual(factory.connectCount, 1)
    }

    func testRemoveRecursivelyThroughPool() async throws {
        let pool = makePool()
        server.serverWrite("/t/a/b/c.txt", contents: Data("x".utf8))
        server.serverWrite("/t/d.txt", contents: Data("y".utf8))
        server.serverMakeDirectory("/t/e")
        try await pool.removeRecursively("/t")
        XCTAssertFalse(server.exists("/t"))
        XCTAssertEqual(server.allPaths(), [])
        try await pool.removeRecursively("/t") // already gone: fine
    }

    func testRetiredSessionIsReplacedAndClosedGracefully() async throws {
        let pool = makePool()
        _ = try await pool.list("/")
        let first = factory.sessions[0]
        first.retire()
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 2)
        // Closing happens in the background.
        try await waitUntil { !first.isAlive }
        XCTAssertTrue(first.wasClosedGracefully)
    }

    // MARK: - Single-flight connects

    func testConcurrentCallersShareOneConnect() async throws {
        let pool = makePool()
        factory.setConnectDelay(.milliseconds(300))
        server.serverWrite("/f", contents: Data())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask { _ = try await pool.stat("/f") }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(factory.connectCount, 1)
    }

    func testCancelledWaiterDoesNotCancelSharedConnect() async throws {
        let pool = makePool()
        factory.setConnectDelay(.milliseconds(300))
        let waiter = Task { try await pool.list("/") }
        let other = Task { try await pool.list("/") }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        await assertThrows(.cancelled) { try await waiter.value }
        _ = try await other.value
        XCTAssertEqual(factory.connectCount, 1)
    }

    // MARK: - Backoff

    func testUnreachableBackoffDoublesAndFailsFast() async throws {
        let pool = makePool()
        let down = RemoteError.unreachable("refused")
        factory.script([down, down, down])

        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 1)
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 1, "fails fast inside the 1 s window")

        clock.advance(1.1)
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 2)

        clock.advance(1.5) // window is now 2 s
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 2)

        clock.advance(0.6)
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 3)

        clock.advance(3.9) // window is now 4 s
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 3)

        clock.advance(0.2)
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 4)
        if case .online = await pool.health {} else { XCTFail("expected online") }
    }

    func testBackoffIsCappedAtThirtySeconds() async throws {
        let pool = makePool()
        let down = RemoteError.unreachable("refused")
        factory.script(Array(repeating: down, count: 10))
        // 1, 2, 4, 8, 16, 30, 30 …
        for _ in 0..<7 {
            await assertThrows(down) { try await pool.list("/") }
            clock.advance(30.01)
        }
        XCTAssertEqual(factory.connectCount, 7)
        await assertThrows(down) { try await pool.list("/") }
        clock.advance(29)
        await assertThrows(down) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 8, "still inside the capped 30 s window")
    }

    func testAuthFailureCooldown() async throws {
        let pool = makePool()
        factory.script([.authenticationFailed("bad password")])
        await assertThrows(.authenticationFailed("bad password")) { try await pool.list("/") }
        let awaited2 = await pool.health
        XCTAssertEqual(awaited2, .authFailed("bad password"))

        clock.advance(299)
        await assertThrows(.authenticationFailed("bad password")) { try await pool.stat("/") }
        XCTAssertEqual(factory.connectCount, 1, "no login attempts during the cooldown")

        clock.advance(2)
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 2)
    }

    func testRestoredSignInFailureKeepsItsCooldown() async throws {
        let pool = makePool()
        await pool.restoreSignInFailure(.authenticationFailed("bad password"), failedAt: clock.now.addingTimeInterval(-200))
        let health = await pool.health
        XCTAssertEqual(health, .authFailed("bad password"))
        await assertThrows(.authenticationFailed("bad password")) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 0, "no login while the earlier cooldown runs")

        clock.advance(101)
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 1)
    }

    func testOnlyRealRejectionsReachTheHandler() async throws {
        let pool = makePool()
        let seen = OSAllocatedUnfairLock<[Date]>(initialState: [])
        await pool.setSignInRejectionHandler { _, at in seen.withLock { $0.append(at) } }
        factory.script([.authenticationFailed("bad password")])
        let rejectedAt = clock.now
        await assertThrows(.authenticationFailed("bad password")) { try await pool.list("/") }
        clock.advance(100)
        await assertThrows(.authenticationFailed("bad password")) { try await pool.list("/") }
        XCTAssertEqual(seen.withLock { $0 }, [rejectedAt], "the cooldown's own answers aren't rejections")
    }

    func testRestoringAnExpiredOrOtherFailureDoesNothing() async throws {
        let pool = makePool()
        await pool.restoreSignInFailure(.authenticationFailed("bad password"), failedAt: clock.now.addingTimeInterval(-301))
        await pool.restoreSignInFailure(.unreachable("down"), failedAt: clock.now)
        let health = await pool.health
        XCTAssertEqual(health, .unknown)
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 1)
    }

    func testResetFailuresEndsCooldown() async throws {
        let pool = makePool()
        factory.script([.hostKeyMismatch(expected: "a", actual: "b")])
        await assertThrows(.hostKeyMismatch(expected: "a", actual: "b")) { try await pool.list("/") }
        let awaited3 = await pool.health
        XCTAssertEqual(awaited3, .hostKeyMismatch)
        await assertThrows(.hostKeyMismatch(expected: "a", actual: "b")) { try await pool.list("/") }
        XCTAssertEqual(factory.connectCount, 1)

        await pool.resetFailures()
        let awaited4 = await pool.health
        XCTAssertEqual(awaited4, .unknown)
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 2)
    }

    func testCancelledConnectIsNotPenalised() async throws {
        let pool = makePool()
        factory.script([.cancelled])
        await assertThrows(.cancelled) { try await pool.list("/") }
        _ = try await pool.list("/")
        XCTAssertEqual(factory.connectCount, 2)
    }

    func testCredentialProviderErrorsAreClassified() async throws {
        let pool = RemoteSessionPool(
            factory: factory,
            credentials: { throw KeychainError.itemNotFound },
            now: clock.provider
        )
        await assertThrows({ if case .authenticationFailed = $0 { return true }; return false }) {
            try await pool.list("/")
        }
        XCTAssertEqual(factory.connectCount, 0)
    }

    // MARK: - Health

    func testHealthCallbackFiresOnCaseChangesOnly() async throws {
        let pool = makePool()
        let awaited5 = await pool.health
        XCTAssertEqual(awaited5, .unknown)
        let down = RemoteError.unreachable("down")
        factory.script([down, .unreachable("still down"), nil])

        await assertThrows(down) { try await pool.list("/") }
        clock.advance(1.1)
        await assertThrows(.unreachable("still down")) { try await pool.list("/") }
        XCTAssertEqual(healthCases, ["offline"], "offline → offline doesn't notify")
        if case .offline(let error, let since) = await pool.health {
            XCTAssertEqual(error, .unreachable("still down"))
            XCTAssertEqual(since.timeIntervalSince1970, clock.now.addingTimeInterval(-1.1).timeIntervalSince1970, accuracy: 0.001)
        } else {
            XCTFail("expected offline")
        }

        clock.advance(2.1)
        _ = try await pool.list("/")
        _ = try await pool.list("/")
        _ = try await pool.stat("/")
        XCTAssertEqual(healthCases, ["offline", "online"])

        factory.sessions.last?.kill()
        factory.script([.authenticationFailed("nope")])
        await assertThrows(.authenticationFailed("nope")) { try await pool.list("/") }
        XCTAssertEqual(healthCases, ["offline", "online", "authFailed"])
    }

    // MARK: - Lanes

    func testSlowDownloadDoesNotBlockControlLane() async throws {
        let pool = makePool()
        server.serverWrite("/big", contents: Data(count: 10))
        server.setLatency(.seconds(2), for: .download)
        let destination = makeLocalDestination()
        defer { try? FileManager.default.removeItem(at: destination) }

        let download = Task { try await pool.download("/big", to: destination, progress: nil) }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        _ = try await pool.list("/")
        _ = try await pool.stat("/big")
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(1000))
        _ = try await download.value
        XCTAssertEqual(factory.connectCount, 2, "one control session, one transfer session")
    }

    func testTransfersWaitForAFreeSessionAndNeverUseControl() async throws {
        let pool = makePool(maxTransferSessions: 1)
        server.serverWrite("/f", contents: Data("x".utf8))
        server.setLatency(.milliseconds(300), for: .download)

        let start = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    let destination = makeLocalDestination()
                    defer { try? FileManager.default.removeItem(at: destination) }
                    try await pool.download("/f", to: destination, progress: nil)
                }
            }
            try await group.waitForAll()
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(850), "three transfers ran one after another")
        XCTAssertEqual(factory.connectCount, 1, "only the transfer session was ever opened")
    }

    func testCancellingAQueuedTransferIsPrompt() async throws {
        let pool = makePool(maxTransferSessions: 1)
        server.serverWrite("/f", contents: Data("x".utf8))
        server.setLatency(.seconds(2), for: .download)
        let busy = Task {
            let destination = makeLocalDestination()
            defer { try? FileManager.default.removeItem(at: destination) }
            try await pool.download("/f", to: destination, progress: nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        let queued = Task {
            try await pool.download("/f", to: makeLocalDestination(), progress: nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        queued.cancel()
        await assertThrows(.cancelled) { try await queued.value }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        busy.cancel()
        _ = try? await busy.value
    }

    // MARK: - Upload cleanup

    func testTemporaryFileFromDeadSessionIsCleanedUp() async throws {
        let pool = makePool()
        let source = try makeLocalFile(Data("payload".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        server.serverMakeDirectory("/dir")

        // Make the transfer session exist first so we can sabotage it.
        try await pool.upload(from: source, to: "/dir/warmup", progress: nil)
        let transfer = try XCTUnwrap(factory.sessions.last)
        transfer.dieDuringNextUpload()

        try await pool.upload(from: source, to: "/dir/file", progress: nil)
        XCTAssertEqual(server.contents(of: "/dir/file"), Data("payload".utf8))
        try await waitUntil {
            !self.server.allPaths().contains { RemoteTempNaming.isTemporary(RemotePath.filename(of: $0)) }
        }
    }

    func testCleanupWaitsForTheServerAndIsSaved() async throws {
        let pool = makePool()
        let saved = OSAllocatedUnfairLock<[[PendingTemporaryCleanup]]>(initialState: [])
        await pool.setPendingCleanups([]) { list in saved.withLock { $0.append(list) } }
        let source = try makeLocalFile(Data("payload".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        server.serverMakeDirectory("/dir")
        try await pool.upload(from: source, to: "/dir/warmup", progress: nil)
        let transfer = try XCTUnwrap(factory.sessions.last)
        for session in factory.sessions where session !== transfer { session.kill() }

        // The connection drops mid-upload and the server stays down.
        transfer.dieDuringNextUpload()
        factory.script(Array(repeating: RemoteError.unreachable("down"), count: 50))
        do {
            try await pool.upload(from: source, to: "/dir/file", progress: nil)
            XCTFail("expected the upload to fail")
        } catch {}
        let isTemporary = { (path: String) in RemoteTempNaming.isTemporary(RemotePath.filename(of: path)) }
        try await waitUntil { saved.withLock { $0.last?.count == 1 } }
        XCTAssertTrue(server.allPaths().contains(where: isTemporary), "can't be removed while the server is down")

        // Back up: the next connect removes it.
        factory.script([])
        clock.advance(60)
        _ = try await pool.list("/dir")
        try await waitUntil { !self.server.allPaths().contains(where: isTemporary) }
        try await waitUntil { saved.withLock { $0.last?.isEmpty == true } }
    }

    func testSavedCleanupsAreDoneAfterTheNextConnect() async throws {
        let pool = makePool()
        server.serverMakeDirectory("/dir")
        server.serverWrite("/dir/file", contents: Data("new".utf8))
        server.serverWrite("/dir/.file.moor-upload-1a2b3c4d", contents: Data("p".utf8))
        let earlier = PendingTemporaryCleanup(path: "/dir/.file.moor-upload-1a2b3c4d", target: "/dir/file", completeSize: 3, since: clock.now)
        await pool.setPendingCleanups([earlier], onChange: nil)
        XCTAssertEqual(factory.connectCount, 0, "never dials just to clean up")
        _ = try await pool.list("/dir")
        try await waitUntil { !self.server.allPaths().contains("/dir/.file.moor-upload-1a2b3c4d") }
    }

    // MARK: - Shutdown and factory

    func testShutdownClosesSessionsAndRejectsCalls() async throws {
        let pool = makePool()
        server.serverWrite("/f", contents: Data())
        _ = try await pool.list("/")
        let destination = makeLocalDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        try await pool.download("/f", to: destination, progress: nil)
        await pool.shutdown()
        XCTAssertTrue(factory.sessions.allSatisfy { !$0.isAlive })
        await assertThrows(.cancelled) { try await pool.list("/") }
        await assertThrows(.cancelled) { try await pool.download("/f", to: destination, progress: nil) }
    }

    func testMakePool() throws {
        let sftp = ServerConnection(nickname: "s", networkProtocol: .sftp, host: "h", username: "u",
                                    authentication: .password(keychainReference: "r"))
        XCTAssertNoThrow(try RemoteFileSystems.makePool(connection: sftp, credentials: { .password("x") }))
        for proto in [NetworkProtocol.ftp, .ftps] {
            let connection = ServerConnection(nickname: "f", networkProtocol: proto, host: "h", username: "u",
                                              authentication: .password(keychainReference: "r"))
            XCTAssertThrowsError(try RemoteFileSystems.makePool(connection: connection, credentials: { .password("x") }))
        }
    }

    func testMakeRoutesEachProtocol() throws {
        func connection(_ proto: NetworkProtocol, port: Int? = nil) -> ServerConnection {
            ServerConnection(nickname: "c", networkProtocol: proto, host: "h", port: port, username: "u",
                             authentication: .password(keychainReference: "r"))
        }
        XCTAssertTrue(try RemoteFileSystems.make(connection: connection(.sftp), credentials: { .password("x") }) is RemoteSessionPool)
        XCTAssertTrue(try RemoteFileSystems.make(connection: connection(.ftp), credentials: { .password("x") }) is FTPFileSystem)
        XCTAssertTrue(try RemoteFileSystems.make(connection: connection(.ftps, port: 990), credentials: { .password("x") }) is FTPFileSystem)
        // FTP needs a password; a key can't sign in.
        XCTAssertThrowsError(try RemoteFileSystems.make(
            connection: connection(.ftp),
            credentials: { .privateKeyMaterial(pem: "k", passphrase: nil) }))
    }

    // MARK: - Helpers

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                XCTFail("condition not met in time")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
