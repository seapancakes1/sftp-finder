import XCTest
@testable import MoorCore

/// Integration tests for `FTPFileSystem` against `scripts/test-ftp-server.py`.
///
///   eval "$(scripts/test-ftp-server.sh start | sed 's/^export /export TEST_RUNNER_/')"
///   xcodebuild ... test -only-testing:MoorCoreTests/FTPFileSystemIntegrationTests
///
/// Skipped unless `MOOR_TEST_FTP_*` (or the `TEST_RUNNER_`-prefixed form
/// xcodebuild forwards) is set. The suite runs twice: against the main
/// server (MLSD/MLST) and, via `FTPFileSystemLISTFallbackTests`, against the
/// alternate one (no MLSD, RNTO overwrites, RMD answers 553).
class FTPFileSystemIntegrationTests: XCTestCase {
    /// Which server these tests talk to.
    var usesAlternateServer: Bool { false }

    var fs: FTPFileSystem!
    var root: URL!
    var port: Int!
    var scratch: String!       // remote path of this test's private directory
    var scratchURL: URL!       // the same directory on local disk
    var host: String!
    var user: String!
    var password: String!

    private static func env(_ key: String) -> String? {
        let environment = ProcessInfo.processInfo.environment
        return environment["MOOR_TEST_FTP_\(key)"] ?? environment["TEST_RUNNER_MOOR_TEST_FTP_\(key)"]
    }

    override func setUpWithError() throws {
        guard let host = Self.env("HOST"),
              let portText = Self.env(usesAlternateServer ? "ALT_PORT" : "PORT"), let port = Int(portText),
              let user = Self.env("USER"), let password = Self.env("PASSWORD"),
              let rootPath = Self.env("ROOT") else {
            throw XCTSkip("MOOR_TEST_FTP_* not set; run scripts/test-ftp-server.sh start")
        }
        self.host = host; self.port = port; self.user = user; self.password = password
        root = URL(fileURLWithPath: rootPath, isDirectory: true)
        fs = FTPFileSystem(host: host, port: port, username: user, password: password)
        let name = "t-" + UUID().uuidString.prefix(8)
        scratch = "/" + name
        scratchURL = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: scratchURL, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let scratchURL { try? FileManager.default.removeItem(at: scratchURL) }
    }

    // MARK: helpers

    private func localTemp(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("moor-ftp-\(name)")
    }

    private func randomData(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            arc4random_buf(base, count)
        }
        return data
    }

    private func assertThrows<T>(_ expected: RemoteError, _ body: () async throws -> T,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as RemoteError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error type: \(error)", file: file, line: line)
        }
    }

    private func remote(_ name: String) -> String { scratch + "/" + name }
    private func local(_ name: String) -> URL { scratchURL.appendingPathComponent(name) }

    // MARK: list / stat

    func testListReturnsFilesAndDirectoriesWithAttributes() async throws {
        try Data("hello".utf8).write(to: local("a.txt"))
        try FileManager.default.createDirectory(at: local("sub dir"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: local("weird #1 %20 \u{FC}.txt"))

        let items = try await fs.list(scratch)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["a.txt", "sub dir", "weird #1 %20 \u{FC}.txt"])
        XCTAssertFalse(byName.keys.contains(".") || byName.keys.contains(".."))

        let file = try XCTUnwrap(byName["a.txt"])
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.size, 5)
        XCTAssertEqual(file.path, remote("a.txt"))
        XCTAssertEqual(byName["sub dir"]?.kind, .directory)
        let mtime = try XCTUnwrap(file.modifiedAt)
        XCTAssertLessThan(abs(mtime.timeIntervalSinceNow), 120)
        XCTAssertEqual(mtime.timeIntervalSince1970, mtime.timeIntervalSince1970.rounded(.down))
    }

    func testListRoot() async throws {
        let items = try await fs.list("/")
        XCTAssertTrue(items.contains { $0.name == String(scratch.dropFirst()) && $0.kind == .directory })
    }

    func testListMissingAndWrongKind() async throws {
        try Data("x".utf8).write(to: local("f.txt"))
        await assertThrows(.notFound(path: remote("nope"))) { try await fs.list(remote("nope")) }
        await assertThrows(.wrongKind(path: remote("f.txt"))) { try await fs.list(remote("f.txt")) }
    }

    func testStat() async throws {
        try Data("12345678".utf8).write(to: local("s.txt"))
        try FileManager.default.createDirectory(at: local("d"), withIntermediateDirectories: true)

        let file = try await fs.stat(remote("s.txt"))
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.size, 8)
        XCTAssertEqual(file.name, "s.txt")
        let dir = try await fs.stat(remote("d"))
        XCTAssertEqual(dir.kind, .directory)
        let rootItem = try await fs.stat("/")
        XCTAssertEqual(rootItem.kind, .directory)
        await assertThrows(.notFound(path: remote("missing"))) { try await fs.stat(remote("missing")) }
        await assertThrows(.notFound(path: "/no-such-dir/x")) { try await fs.stat("/no-such-dir/x") }
    }

    // MARK: transfers

    func testDownloadRoundTripWithProgress() async throws {
        let payload = randomData(5 * 1024 * 1024)
        try payload.write(to: local("big.bin"))
        let dest = localTemp()
        defer { try? FileManager.default.removeItem(at: dest) }

        let seen = ProgressLog()
        let item = try await fs.download(remote("big.bin"), to: dest) { seen.add($0) }
        XCTAssertEqual(item.size, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: dest), payload)
        let values = seen.values
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values, values.sorted(), "progress must be monotonic")
        XCTAssertEqual(values.last, Int64(payload.count))
    }

    func testDownloadErrors() async throws {
        let dest = localTemp()
        defer { try? FileManager.default.removeItem(at: dest) }
        await assertThrows(.notFound(path: remote("none.txt"))) { try await fs.download(remote("none.txt"), to: dest, progress: nil) }
        try FileManager.default.createDirectory(at: local("dir"), withIntermediateDirectories: true)
        await assertThrows(.wrongKind(path: remote("dir"))) { try await fs.download(remote("dir"), to: dest, progress: nil) }
    }

    func testDownloadEmptyFileAndTruncatesExistingLocal() async throws {
        try Data().write(to: local("empty"))
        let dest = localTemp()
        try Data("old contents that are longer".utf8).write(to: dest)
        defer { try? FileManager.default.removeItem(at: dest) }
        try await fs.download(remote("empty"), to: dest, progress: nil)
        XCTAssertEqual(try Data(contentsOf: dest).count, 0)
    }

    func testUploadRoundTripStreams5MB() async throws {
        let payload = randomData(5 * 1024 * 1024)
        let src = localTemp()
        try payload.write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let seen = ProgressLog()
        let item = try await fs.upload(from: src, to: remote("up.bin")) { seen.add($0) }
        XCTAssertEqual(item.size, Int64(payload.count))
        XCTAssertEqual(item.path, remote("up.bin"))
        XCTAssertEqual(try Data(contentsOf: local("up.bin")), payload)
        XCTAssertEqual(seen.values.last, Int64(payload.count))
        try assertNoTemporaries()
    }

    func testAtomicUploadReplacesExistingFile() async throws {
        try Data("old".utf8).write(to: local("r.txt"))
        let src = localTemp()
        try Data("brand new contents".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let item = try await fs.upload(from: src, to: remote("r.txt"), progress: nil)
        XCTAssertEqual(item.size, 18)
        XCTAssertEqual(try String(contentsOf: local("r.txt")), "brand new contents")
        try assertNoTemporaries()
    }

    func testSavingThroughASymlinkChangesTheFileItPointsTo() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: local("real"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: local("real/target.txt"))
        try fm.createDirectory(at: local("links"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: local("links/via-dotdot.txt").path, withDestinationPath: "../real/target.txt")
        try fm.createSymbolicLink(atPath: local("links/hop.txt").path, withDestinationPath: "via-dotdot.txt")
        let src = localTemp()
        defer { try? fm.removeItem(at: src) }

        try Data("first save".utf8).write(to: src)
        let item = try await fs.upload(from: src, to: remote("links/via-dotdot.txt"), progress: nil)
        XCTAssertEqual(item.path, remote("links/via-dotdot.txt"))
        XCTAssertEqual(item.kind, .file)
        XCTAssertEqual(item.size, 10)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: local("links/via-dotdot.txt").path), "../real/target.txt")
        XCTAssertEqual(try String(contentsOf: local("real/target.txt")), "first save")

        try Data("through two links".utf8).write(to: src)
        _ = try await fs.upload(from: src, to: remote("links/hop.txt"), progress: nil)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: local("links/hop.txt").path), "via-dotdot.txt")
        XCTAssertEqual(try String(contentsOf: local("real/target.txt")), "through two links")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: local("real").path), ["target.txt"], "no temporaries left")
        try assertNoTemporaries()
    }

    func testSavingOverALinkThatPointsNowhereReplacesIt() async throws {
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: local("dangling.txt").path, withDestinationPath: "gone.txt")
        // An absolute target is a path on the server's disk, which needn't
        // be one in the FTP view; here it isn't.
        try Data("x".utf8).write(to: local("elsewhere.txt"))
        try fm.createSymbolicLink(atPath: local("absolute.txt").path, withDestinationPath: local("elsewhere.txt").path)
        let src = localTemp()
        try Data("plain now".utf8).write(to: src)
        defer { try? fm.removeItem(at: src) }

        for name in ["dangling.txt", "absolute.txt"] {
            _ = try await fs.upload(from: src, to: remote(name), progress: nil)
            XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: local(name).path), "\(name) is a plain file now")
            XCTAssertEqual(try String(contentsOf: local(name)), "plain now")
        }
        XCTAssertFalse(fm.fileExists(atPath: local("gone.txt").path))
        XCTAssertEqual(try String(contentsOf: local("elsewhere.txt")), "x")
        try assertNoTemporaries()
    }

    func testUploadToMissingParentIsNotFound() async throws {
        let src = localTemp()
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        await assertThrows(.notFound(path: remote("missing-dir"))) {
            try await fs.upload(from: src, to: remote("missing-dir/f.txt"), progress: nil)
        }
    }

    func testUploadOverDirectoryIsWrongKindAndLeavesNoTemp() async throws {
        try FileManager.default.createDirectory(at: local("adir"), withIntermediateDirectories: true)
        let src = localTemp()
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        await assertThrows(.wrongKind(path: remote("adir"))) { try await fs.upload(from: src, to: remote("adir"), progress: nil) }
        try assertNoTemporaries()
    }

    func testSpecialCharacterNamesRoundTrip() async throws {
        let name = "sp ace #hash %25 100% \u{E9}\u{4E2D}.txt"
        let src = localTemp()
        try Data("special".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let item = try await fs.upload(from: src, to: remote(name), progress: nil)
        XCTAssertEqual(item.name, name)
        XCTAssertEqual(try String(contentsOf: local(name)), "special")

        let dest = localTemp()
        defer { try? FileManager.default.removeItem(at: dest) }
        try await fs.download(remote(name), to: dest, progress: nil)
        XCTAssertEqual(try String(contentsOf: dest), "special")

        let dirName = "dir #1 %"
        try await fs.createDirectory(remote(dirName))
        try await fs.rename(remote(name), to: remote(dirName + "/moved #.txt"))
        XCTAssertEqual(try String(contentsOf: local(dirName + "/moved #.txt")), "special")
        let listed = try await fs.list(remote(dirName))
        XCTAssertEqual(listed.map(\.name), ["moved #.txt"])
        try await fs.removeRecursively(remote(dirName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local(dirName).path))
    }

    // MARK: directories, remove, rename

    func testCreateDirectory() async throws {
        let item = try await fs.createDirectory(remote("newdir"))
        XCTAssertEqual(item.kind, .directory)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: local("newdir").path, isDirectory: &isDir) && isDir.boolValue)

        await assertThrows(.alreadyExists(path: remote("newdir"))) { try await fs.createDirectory(remote("newdir")) }
        try Data("x".utf8).write(to: local("afile"))
        await assertThrows(.alreadyExists(path: remote("afile"))) { try await fs.createDirectory(remote("afile")) }
        await assertThrows(.notFound(path: remote("no/parent"))) { try await fs.createDirectory(remote("no/parent")) }
    }

    func testRemoveFile() async throws {
        try Data("x".utf8).write(to: local("gone.txt"))
        try await fs.removeFile(remote("gone.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local("gone.txt").path))
        await assertThrows(.notFound(path: remote("gone.txt"))) { try await fs.removeFile(remote("gone.txt")) }
        try FileManager.default.createDirectory(at: local("keep"), withIntermediateDirectories: true)
        await assertThrows(.wrongKind(path: remote("keep"))) { try await fs.removeFile(remote("keep")) }
    }

    func testRemoveDirectory() async throws {
        try FileManager.default.createDirectory(at: local("empty"), withIntermediateDirectories: true)
        try await fs.removeDirectory(remote("empty"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local("empty").path))

        try FileManager.default.createDirectory(at: local("full"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: local("full/f"))
        await assertThrows(.notEmpty(path: remote("full"))) { try await fs.removeDirectory(remote("full")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: local("full/f").path))

        await assertThrows(.notFound(path: remote("nothing"))) { try await fs.removeDirectory(remote("nothing")) }
        try Data("x".utf8).write(to: local("plain"))
        await assertThrows(.wrongKind(path: remote("plain"))) { try await fs.removeDirectory(remote("plain")) }
    }

    func testRemoveRecursively() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: local("tree/a/b/c"), withIntermediateDirectories: true)
        try fm.createDirectory(at: local("tree/empty"), withIntermediateDirectories: true)
        for path in ["tree/f1", "tree/a/f2", "tree/a/b/f3", "tree/a/b/c/f4"] { try Data("x".utf8).write(to: local(path)) }

        try await fs.removeRecursively(remote("tree"))
        XCTAssertFalse(fm.fileExists(atPath: local("tree").path))
        // Missing path succeeds; a plain file is removed too.
        try await fs.removeRecursively(remote("tree"))
        try Data("x".utf8).write(to: local("lonely"))
        try await fs.removeRecursively(remote("lonely"))
        XCTAssertFalse(fm.fileExists(atPath: local("lonely").path))
    }

    func testRemoveRecursivelyDoesNotFollowSymlinks() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: local("precious"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: local("precious/keep.txt"))
        try fm.createDirectory(at: local("victim"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: local("victim/link"), withDestinationURL: local("precious"))
        try await fs.removeRecursively(remote("victim"))
        XCTAssertFalse(fm.fileExists(atPath: local("victim").path))
        XCTAssertTrue(fm.fileExists(atPath: local("precious/keep.txt").path), "link targets must survive")
    }

    func testRemoveRecursivelyOnALinkRemovesOnlyTheLink() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: local("precious"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: local("precious/keep.txt"))
        try fm.createSymbolicLink(at: local("shortcut"), withDestinationURL: local("precious"))
        try await fs.removeRecursively(remote("shortcut"))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: local("shortcut").path), "the link itself goes")
        XCTAssertTrue(fm.fileExists(atPath: local("precious/keep.txt").path), "its target's contents must survive")
    }

    func testRemoveRecursivelyRefusesRoot() async {
        await assertThrows(.other("Refusing to remove the server root")) { try await fs.removeRecursively("/") }
    }

    func testRenameDoesNotOverwrite() async throws {
        try Data("from".utf8).write(to: local("from.txt"))
        try Data("target".utf8).write(to: local("to.txt"))

        await assertThrows(.alreadyExists(path: remote("to.txt"))) { try await fs.rename(remote("from.txt"), to: remote("to.txt")) }
        XCTAssertEqual(try String(contentsOf: local("from.txt")), "from")
        XCTAssertEqual(try String(contentsOf: local("to.txt")), "target")

        try await fs.rename(remote("from.txt"), to: remote("fresh.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: local("from.txt").path))
        XCTAssertEqual(try String(contentsOf: local("fresh.txt")), "from")

        await assertThrows(.notFound(path: remote("ghost"))) { try await fs.rename(remote("ghost"), to: remote("anything")) }
        await assertThrows(.notFound(path: remote("nodir/x"))) { try await fs.rename(remote("fresh.txt"), to: remote("nodir/x")) }
    }

    func testRenameDirectory() async throws {
        try FileManager.default.createDirectory(at: local("d1"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: local("d1/f"))
        try await fs.rename(remote("d1"), to: remote("d2"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: local("d2/f").path))
    }

    // MARK: cancellation, concurrency, failures

    func testCancellingLargeDownloadThrowsCancelledPromptly() async throws {
        // "slow-" files are served at ~1 MB/s by the test server.
        try Data(count: 40 * 1024 * 1024).write(to: local("slow-big.bin"))
        let dest = localTemp()
        defer { try? FileManager.default.removeItem(at: dest) }

        let started = ProgressLog()
        let task = Task { [fs] () -> Void in
            _ = try await fs!.download(self.remote("slow-big.bin"), to: dest) { started.add($0) }
        }
        // Wait until bytes are actually flowing.
        for _ in 0..<100 where started.values.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(started.values.isEmpty, "download never started")

        let cancelledAt = Date()
        task.cancel()
        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 3, "cancellation must be prompt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "partial download should be removed")
    }

    func testCancellingUploadRemovesTemporary() async throws {
        let src = localTemp()
        try Data(count: 64 * 1024 * 1024).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let task = Task { [fs] () -> Void in
            _ = try await fs!.upload(from: src, to: self.remote("cancelled.bin"), progress: nil)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        do {
            try await task.value  // may legitimately finish first on loopback
        } catch let error as RemoteError {
            XCTAssertEqual(error, .cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: local("cancelled.bin").path))
        }
        try assertNoTemporaries()
    }

    func testCancelledBeforeStartThrowsCancelled() async throws {
        let task = Task { [fs] () -> [RemoteItem] in
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return try await fs!.list("/")
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Thrown by Task.sleep before we reach the file system; the file
            // system's own pre-cancelled path is covered below.
        }
        let pre = Task { [fs] () -> [RemoteItem] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fs!.list("/")
        }
        do {
            _ = try await pre.value
            XCTFail("expected cancellation")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testConcurrentOperationsFromManyTasks() async throws {
        let payloads = (0..<12).map { _ in randomData(300 * 1024) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, payload) in payloads.enumerated() {
                group.addTask { [fs, scratch] in
                    let src = FileManager.default.temporaryDirectory.appendingPathComponent("moor-ftp-c\(index)-\(UUID().uuidString)")
                    let dst = FileManager.default.temporaryDirectory.appendingPathComponent("moor-ftp-d\(index)-\(UUID().uuidString)")
                    defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: dst) }
                    try payload.write(to: src)
                    let path = "\(scratch!)/file-\(index).bin"
                    try await fs!.upload(from: src, to: path, progress: nil)
                    let item = try await fs!.stat(path)
                    XCTAssertEqual(item.size, Int64(payload.count))
                    _ = try await fs!.list(scratch!)
                    try await fs!.download(path, to: dst, progress: nil)
                    XCTAssertEqual(try Data(contentsOf: dst), payload)
                }
            }
            try await group.waitForAll()
        }
        let items = try await fs.list(scratch)
        XCTAssertEqual(items.count, 12)
        try assertNoTemporaries()
    }

    func testUnreachableHostIsUnreachableQuickly() async throws {
        let closedPort = try Self.closedPort()
        let dead = FTPFileSystem(host: "127.0.0.1", port: closedPort, username: "u", password: "p")
        let started = Date()
        do {
            _ = try await dead.list("/")
            XCTFail("expected failure")
        } catch let error as RemoteError {
            guard case .unreachable = error else { return XCTFail("expected unreachable, got \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 12)
    }

    func testWrongPasswordIsAuthenticationFailed() async throws {
        let bad = FTPFileSystem(host: host, port: port, username: user, password: password + "-wrong")
        do {
            _ = try await bad.list("/")
            XCTFail("expected failure")
        } catch let error as RemoteError {
            guard case .authenticationFailed = error else { return XCTFail("expected authenticationFailed, got \(error)") }
        }
    }

    func testAfterARejectedLoginOperationsFailWithoutLoggingIn() async throws {
        let bad = FTPFileSystem(host: host, port: port, username: user, password: password + "-wrong")
        do {
            _ = try await bad.list("/")
            XCTFail("expected failure")
        } catch RemoteError.authenticationFailed {}
        let started = Date()
        for _ in 0..<5 {
            do {
                _ = try await bad.stat("/a")
                XCTFail("expected failure")
            } catch RemoteError.authenticationFailed {}
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "the cooldown answers without connecting")
    }

    func testRestoredSignInCooldownBlocksUntilReset() async throws {
        let fs = FTPFileSystem(host: host, port: port, username: user, password: password)
        await fs.restoreSignInFailure(.authenticationFailed("rejected earlier"), failedAt: Date().addingTimeInterval(-10))
        do {
            _ = try await fs.list("/")
            XCTFail("expected the restored cooldown")
        } catch RemoteError.authenticationFailed(let message) {
            XCTAssertEqual(message, "rejected earlier")
        }
        await fs.resetFailures()
        _ = try await fs.list("/")
    }

    // MARK: utilities

    private func assertNoTemporaries(file: StaticString = #filePath, line: UInt = #line) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: scratchURL.path)
        XCTAssertEqual(names.filter { RemoteTempNaming.isTemporary($0) }, [], "leftover upload temporaries", file: file, line: line)
    }

    private static func closedPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw XCTSkip("could not bind a probe socket") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { throw XCTSkip("getsockname failed") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

/// Same suite against the alternate server: no MLSD/MLST (LIST fallback),
/// RNTO overwrites silently, and RMD on a non-empty folder answers 553.
final class FTPFileSystemLISTFallbackTests: FTPFileSystemIntegrationTests {
    override var usesAlternateServer: Bool { true }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int64] = []
    func add(_ value: Int64) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [Int64] { lock.lock(); defer { lock.unlock() }; return storage }
}
