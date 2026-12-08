import XCTest
@testable import MoorCore

final class InMemoryRemoteFileSystemTests: XCTestCase {
    private var clock: TestClock!
    private var fs: InMemoryRemoteFileSystem!

    override func setUp() {
        super.setUp()
        clock = TestClock()
        clock.advance(0.75) // fractional seconds must be truncated
        fs = InMemoryRemoteFileSystem(clock: clock.provider)
    }

    func testRootExistsAndListsChildren() async throws {
        let awaited1 = try await fs.stat("/").kind
        XCTAssertEqual(awaited1, .directory)
        let awaited2 = try await fs.list("/")
        XCTAssertEqual(awaited2, [])
        fs.serverWrite("/a/b.txt", contents: Data("hi".utf8))
        let root = try await fs.list("")
        XCTAssertEqual(root.map(\.path), ["/a"])
        let child = try await fs.list("/a/")
        XCTAssertEqual(child.count, 1)
        XCTAssertEqual(child[0].name, "b.txt")
        XCTAssertEqual(child[0].kind, .file)
        XCTAssertEqual(child[0].size, 2)
        XCTAssertEqual(child[0].permissions, 0o644)
    }

    func testModificationTimesAreWholeSecondsFromTheClock() async throws {
        let item = try await fs.createDirectory("/d")
        XCTAssertEqual(item.modifiedAt?.timeIntervalSince1970, clock.now.timeIntervalSince1970.rounded(.down))
        XCTAssertEqual(item.modifiedAt?.timeIntervalSince1970.truncatingRemainder(dividingBy: 1), 0)
    }

    func testParentDirectoryMtimeChangesWithEntries() async throws {
        fs.serverMakeDirectory("/d")
        let before = try await fs.stat("/d").modifiedAt
        clock.advance(10)
        let source = try makeLocalFile(Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        try await fs.upload(from: source, to: "/d/f", progress: nil)
        let after = try await fs.stat("/d").modifiedAt
        XCTAssertEqual(after?.timeIntervalSince(before ?? .distantPast), 10)
    }

    func testListErrors() async throws {
        fs.serverWrite("/f", contents: Data())
        await assertThrows(.notFound(path: "/nope")) { try await fs.list("/nope") }
        await assertThrows(.wrongKind(path: "/f")) { try await fs.list("/f") }
        await assertThrows(.notFound(path: "/nope")) { try await fs.stat("/nope") }
    }

    func testDownload() async throws {
        fs.serverWrite("/f", contents: Data("content".utf8))
        let destination = makeLocalDestination()
        defer { try? FileManager.default.removeItem(at: destination) }
        try Data("old and longer".utf8).write(to: destination)
        let recorder = ProgressRecorder()
        let item = try await fs.download("/f", to: destination, progress: recorder.callback)
        XCTAssertEqual(try Data(contentsOf: destination), Data("content".utf8), "destination is truncated")
        XCTAssertEqual(item.size, 7)
        XCTAssertEqual(recorder.values.last, 7)
        fs.serverMakeDirectory("/d")
        await assertThrows(.wrongKind(path: "/d")) { try await fs.download("/d", to: destination, progress: nil) }
        await assertThrows(.notFound(path: "/x")) { try await fs.download("/x", to: destination, progress: nil) }
    }

    func testUploadSemantics() async throws {
        let source = try makeLocalFile(Data("v1".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        await assertThrows(.notFound(path: "/missing")) { try await fs.upload(from: source, to: "/missing/f", progress: nil) }
        fs.serverMakeDirectory("/d/sub")
        await assertThrows(.wrongKind(path: "/d/sub")) { try await fs.upload(from: source, to: "/d/sub", progress: nil) }

        let created = try await fs.upload(from: source, to: "/d/f", progress: nil)
        XCTAssertEqual(created.size, 2)
        try Data("version 2".utf8).write(to: source)
        let replaced = try await fs.upload(from: source, to: "/d/f", progress: nil)
        XCTAssertEqual(replaced.size, 9)
        XCTAssertEqual(fs.contents(of: "/d/f"), Data("version 2".utf8))
    }

    func testCreateDirectorySemantics() async throws {
        try await fs.createDirectory("/a")
        await assertThrows(.alreadyExists(path: "/a")) { try await fs.createDirectory("/a") }
        fs.serverWrite("/f", contents: Data())
        await assertThrows(.alreadyExists(path: "/f")) { try await fs.createDirectory("/f") }
        await assertThrows(.notFound(path: "/x/y")) { try await fs.createDirectory("/x/y/z") }
    }

    func testRemoveSemantics() async throws {
        fs.serverWrite("/d/f", contents: Data())
        await assertThrows(.wrongKind(path: "/d")) { try await fs.removeFile("/d") }
        await assertThrows(.notEmpty(path: "/d")) { try await fs.removeDirectory("/d") }
        await assertThrows(.wrongKind(path: "/d/f")) { try await fs.removeDirectory("/d/f") }
        try await fs.removeFile("/d/f")
        await assertThrows(.notFound(path: "/d/f")) { try await fs.removeFile("/d/f") }
        try await fs.removeDirectory("/d")
        await assertThrows(.notFound(path: "/d")) { try await fs.removeDirectory("/d") }

        fs.serverWrite("/t/a/b/c", contents: Data())
        try await fs.removeRecursively("/t")
        XCTAssertFalse(fs.exists("/t/a/b/c"))
        XCTAssertFalse(fs.exists("/t"))
        try await fs.removeRecursively("/t")
    }

    func testRenameNeverOverwrites() async throws {
        fs.serverWrite("/a", contents: Data("a".utf8))
        fs.serverWrite("/b", contents: Data("b".utf8))
        await assertThrows(.alreadyExists(path: "/b")) { try await fs.rename("/a", to: "/b") }
        await assertThrows(.notFound(path: "/zz")) { try await fs.rename("/zz", to: "/c") }
        await assertThrows(.notFound(path: "/no")) { try await fs.rename("/a", to: "/no/c") }
        try await fs.rename("/a", to: "/c")
        XCTAssertEqual(fs.contents(of: "/c"), Data("a".utf8))
        XCTAssertFalse(fs.exists("/a"))
    }

    func testRenameMovesSubtrees() async throws {
        fs.serverWrite("/src/x/y.txt", contents: Data("y".utf8))
        fs.serverMakeDirectory("/dst")
        try await fs.rename("/src", to: "/dst/moved")
        XCTAssertEqual(fs.contents(of: "/dst/moved/x/y.txt"), Data("y".utf8))
        XCTAssertFalse(fs.exists("/src"))
        await assertThrows({ if case .other = $0 { return true }; return false }) {
            try await fs.rename("/dst", to: "/dst/moved/inside")
        }
    }

    func testFaultInjectionAndCounters() async throws {
        fs.failNext(.stat, with: .timedOut(operation: "stat"))
        fs.failNext(.stat, with: .permissionDenied(path: "/"))
        await assertThrows(.timedOut(operation: "stat")) { try await fs.stat("/") }
        await assertThrows(.permissionDenied(path: "/")) { try await fs.stat("/") }
        _ = try await fs.stat("/")
        XCTAssertEqual(fs.callCount(.stat), 3)
        XCTAssertEqual(fs.callCount(.list), 0)

        fs.setOffline(true)
        await assertThrows(.connectionLost("offline")) { try await fs.list("/") }
        fs.serverWrite("/still-works", contents: Data())
        fs.setOffline(false)
        let awaited3 = try await fs.list("/").map(\.name)
        XCTAssertEqual(awaited3, ["still-works"])

        fs.resetCallCounts()
        XCTAssertEqual(fs.totalCallCount, 0)
    }

    func testLatencyIsCancellable() async throws {
        fs.setLatency(.seconds(5), for: .list)
        let task = Task { try await fs.list("/") }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        task.cancel()
        await assertThrows(.cancelled) { try await task.value }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        _ = try await fs.stat("/") // other ops unaffected
    }

    func testServerHelpers() {
        fs.serverWrite("/a/b", contents: Data("1".utf8))
        fs.serverRename("/a", to: "/c/d")
        XCTAssertEqual(fs.contents(of: "/c/d/b"), Data("1".utf8))
        XCTAssertFalse(fs.exists("/a"))
        fs.serverWrite("/e", contents: Data("2".utf8))
        fs.serverRename("/e", to: "/c/d/b") // mv -f replaces
        XCTAssertEqual(fs.contents(of: "/c/d/b"), Data("2".utf8))
        fs.serverRemove("/c")
        XCTAssertEqual(fs.allPaths(), [])
        let date = Date(timeIntervalSince1970: 1_000.9)
        fs.serverWrite("/t", contents: Data(), modifiedAt: date)
        XCTAssertEqual(fs.item(at: "/t")?.modifiedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(fs.totalCallCount, 0, "server helpers bypass counters")
    }

    func testConcurrentAccessIsSafe() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask {
                    if i % 3 == 0 {
                        _ = try? await self.fs.createDirectory("/d\(i % 10)")
                    } else if i % 3 == 1 {
                        _ = try? await self.fs.list("/")
                    } else {
                        self.fs.serverWrite("/d\(i % 10)/f\(i)", contents: Data([UInt8(i % 256)]))
                    }
                }
            }
            try await group.waitForAll()
        }
        XCTAssertFalse(fs.allPaths().isEmpty)
    }
}
