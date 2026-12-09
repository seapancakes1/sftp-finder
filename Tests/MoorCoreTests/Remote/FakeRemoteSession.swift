import Foundation
import os
import XCTest
@testable import MoorCore

/// Manually advanced clock for backoff tests.
final class TestClock: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))

    var now: Date { current.withLock { $0 } }

    func advance(_ seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }

    var provider: @Sendable () -> Date { { self.now } }
}

/// A session over a shared InMemoryRemoteFileSystem ("the server"). Like
/// SFTPSession it runs one operation at a time and dies on errors that
/// invalidate a session.
final class FakeRemoteSession: RemoteSession, Sendable {
    let id: Int
    let server: InMemoryRemoteFileSystem
    private let lock = AsyncFIFOLock()
    private struct State {
        var alive = true
        var retiring = false
        var closedGracefully = false
        var dieDuringNextUpload = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(id: Int, server: InMemoryRemoteFileSystem) {
        self.id = id
        self.server = server
    }

    var isAlive: Bool { state.withLock { $0.alive } }
    var wasClosedGracefully: Bool { state.withLock { $0.closedGracefully } }

    var isReusable: Bool { state.withLock { $0.alive && !$0.retiring } }

    /// Simulates the connection dropping.
    func kill() { state.withLock { $0.alive = false } }

    /// Healthy but asks to be replaced (like SFTPSession after many listings).
    func retire() { state.withLock { $0.retiring = true } }

    /// Next upload writes its temporary file, then the connection drops.
    func dieDuringNextUpload() { state.withLock { $0.dieDuringNextUpload = true } }

    func close(immediately: Bool) async {
        state.withLock {
            $0.alive = false
            $0.closedGracefully = !immediately
        }
    }

    private func run<T>(_ body: () async throws -> T) async throws -> T {
        do {
            try await lock.acquire()
        } catch {
            throw RemoteError.cancelled
        }
        defer { lock.release() }
        guard isAlive else { throw RemoteSessionClosedBeforeSending(reason: "fake session \(id) is dead") }
        do {
            return try await body()
        } catch let error as RemoteError {
            if error.invalidatesSession { kill() }
            throw error
        }
    }

    func list(_ path: String) async throws -> [RemoteItem] { try await run { try await server.list(path) } }
    func listUnresolved(_ path: String) async throws -> [RemoteItem] { try await run { try await server.list(path) } }
    func stat(_ path: String) async throws -> RemoteItem { try await run { try await server.stat(path) } }

    func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        try await run { try await server.download(path, to: localURL, progress: progress) }
    }

    func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        try await upload(from: localURL, to: path, temporaryName: RemoteTempNaming.temporaryName(for: RemotePath.filename(of: path)), progress: progress)
    }

    func upload(from localURL: URL, to path: String, temporaryName: String, progress: TransferProgress?) async throws -> RemoteItem {
        try await run {
            let die = state.withLock { s -> Bool in
                defer { s.dieDuringNextUpload = false }
                return s.dieDuringNextUpload
            }
            if die {
                server.serverWrite(RemotePath.appending(temporaryName, to: RemotePath.parent(of: path)), contents: Data("p".utf8))
                throw RemoteError.connectionLost("dropped mid-upload")
            }
            return try await server.upload(from: localURL, to: path, progress: progress)
        }
    }

    func createDirectory(_ path: String) async throws -> RemoteItem { try await run { try await server.createDirectory(path) } }
    func removeFile(_ path: String) async throws { try await run { try await server.removeFile(path) } }
    func removeDirectory(_ path: String) async throws { try await run { try await server.removeDirectory(path) } }
    func removeRecursively(_ path: String) async throws { try await run { try await server.removeRecursively(path) } }
    func rename(_ oldPath: String, to newPath: String) async throws { try await run { try await server.rename(oldPath, to: newPath) } }
}

/// Scriptable factory. Each connect pops the next scripted outcome
/// (nil = success); an empty script means success.
final class FakeSessionFactory: RemoteSessionFactory, Sendable {
    let server: InMemoryRemoteFileSystem
    private struct State {
        var script: [RemoteError?] = []
        var connectDelay: Duration?
        var connects = 0
        var sessions: [FakeRemoteSession] = []
        var lastCredentials: ResolvedCredentials?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(server: InMemoryRemoteFileSystem) {
        self.server = server
    }

    func script(_ outcomes: [RemoteError?]) { state.withLockUnchecked { $0.script = outcomes } }
    func setConnectDelay(_ delay: Duration?) { state.withLockUnchecked { $0.connectDelay = delay } }
    var connectCount: Int { state.withLockUnchecked { $0.connects } }
    var sessions: [FakeRemoteSession] { state.withLockUnchecked { $0.sessions } }

    func makeSession(credentials: ResolvedCredentials) async throws -> any RemoteSession {
        let (outcome, delay, id) = state.withLockUnchecked { s -> (RemoteError?, Duration?, Int) in
            s.connects += 1
            s.lastCredentials = credentials
            let outcome = s.script.isEmpty ? nil : s.script.removeFirst()
            return (outcome, s.connectDelay, s.connects)
        }
        if let delay { try? await Task.sleep(for: delay) }
        if let outcome { throw outcome }
        let session = FakeRemoteSession(id: id, server: server)
        state.withLockUnchecked { $0.sessions.append(session) }
        return session
    }
}

/// Collects progress callbacks.
final class ProgressRecorder: Sendable {
    private let storage = OSAllocatedUnfairLock<[Int64]>(initialState: [])
    var values: [Int64] { storage.withLock { $0 } }
    var callback: TransferProgress { { value in self.storage.withLock { $0.append(value) } } }
}

func makeLocalFile(_ contents: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-test-\(UUID().uuidString)")
    try contents.write(to: url)
    return url
}

func makeLocalDestination() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("moor-test-dl-\(UUID().uuidString)")
}

/// Asserts `body` throws exactly `expected`.
func assertThrows<T>(
    _ expected: RemoteError,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> T
) async {
    do {
        _ = try await body()
        XCTFail("expected \(expected), got success", file: file, line: line)
    } catch let error as RemoteError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("expected \(expected), got \(error)", file: file, line: line)
    }
}

/// Asserts `body` throws a RemoteError matching `predicate`.
func assertThrows<T>(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ predicate: (RemoteError) -> Bool,
    _ body: () async throws -> T
) async {
    do {
        _ = try await body()
        XCTFail("expected an error, got success", file: file, line: line)
    } catch let error as RemoteError {
        XCTAssertTrue(predicate(error), "unexpected \(error)", file: file, line: line)
    } catch {
        XCTFail("expected a RemoteError, got \(error)", file: file, line: line)
    }
}

