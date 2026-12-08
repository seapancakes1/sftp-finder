import CryptoKit
import Foundation
import os
import Security
import XCTest
@testable import MoorCore

/// `SFTPSession` and `RemoteSessionPool` against the throwaway local sshd
/// from `scripts/test-sftp-server.sh`. Skipped unless `MOOR_TEST_SFTP_*` are
/// set (pass them to xcodebuild as `TEST_RUNNER_MOOR_TEST_SFTP_*`).
///
/// The server runs on this machine as the current user, so its paths are
/// local paths. Tests use that to set up what SFTP can't create (symlinks,
/// permission bits, large fixtures) and to check results independently of
/// the code under test. Every test works in its own `moor-r1-<UUID>`
/// directory under ROOT and removes it afterwards.
final class SFTPSessionIntegrationTests: XCTestCase {
    private static let megabyte = 1024 * 1024

    // MARK: - Metadata and error semantics

    func testMetadataOperationsAndErrorSemantics() async throws {
        let f = try makeFixture()
        let session = try await connect(f)
        let dir = f.path("dir")
        let missing = f.path("missing")

        // createDirectory
        let created = try await session.createDirectory(dir)
        XCTAssertEqual(created.path, dir)
        XCTAssertEqual(created.name, "dir")
        XCTAssertEqual(created.kind, .directory)
        XCTAssertNotNil(created.modifiedAt)
        await assertThrows(.alreadyExists(path: dir)) { try await session.createDirectory(dir) }
        await assertThrows(.notFound(path: missing)) { try await session.createDirectory(missing + "/child") }

        // list
        let emptyListing = try await session.list(dir)
        XCTAssertEqual(emptyListing, [])
        await assertThrows(.notFound(path: missing)) { try await session.list(missing) }

        // upload, stat, list
        let a = dir + "/a.txt"
        let hello = try f.writeLocal(Data("hello".utf8))
        let uploaded = try await session.upload(from: hello, to: a, progress: nil)
        XCTAssertEqual(uploaded.path, a)
        XCTAssertEqual(uploaded.kind, .file)
        XCTAssertEqual(uploaded.size, 5)
        let localModified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: a)[.modificationDate] as? Date)
        XCTAssertEqual(uploaded.modifiedAt, Date(timeIntervalSince1970: localModified.timeIntervalSince1970.rounded(.down)))
        XCTAssertNotNil(uploaded.permissions)

        let viaUntidyPath = try await session.stat(f.scratch + "//dir//a.txt/")
        XCTAssertEqual(viaUntidyPath.path, a)
        XCTAssertEqual(viaUntidyPath.size, 5)
        let listing = try await session.list(dir + "/")
        XCTAssertEqual(listing.map(\.name), ["a.txt"])
        XCTAssertEqual(listing.first?.path, a)
        XCTAssertEqual(listing.first?.size, 5)
        XCTAssertEqual(listing.first?.kind, .file)
        let scratchListing = try await session.list(f.scratch)
        XCTAssertEqual(scratchListing.first(where: { $0.name == "dir" })?.kind, .directory)

        await assertThrows(.wrongKind(path: a)) { try await session.list(a) }
        await assertThrows(.notFound(path: dir + "/none")) { try await session.stat(dir + "/none") }
        await assertThrows(.notFound(path: missing)) { try await session.upload(from: hello, to: missing + "/x.txt", progress: nil) }
        await assertThrows(.wrongKind(path: dir)) { try await session.upload(from: hello, to: dir, progress: nil) }
        await assertThrows(.wrongKind(path: dir)) { try await session.download(dir, to: f.localURL("d1"), progress: nil) }
        await assertThrows(.notFound(path: dir + "/none")) { try await session.download(dir + "/none", to: f.localURL("d2"), progress: nil) }

        // rename never overwrites
        let b = dir + "/b.txt"
        try await session.upload(from: try f.writeLocal(Data("bee".utf8)), to: b, progress: nil)
        await assertThrows(.alreadyExists(path: b)) { try await session.rename(a, to: b) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: a)), Data("hello".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: b)), Data("bee".utf8))
        let c = dir + "/c.txt"
        try await session.rename(a, to: c)
        await assertThrows(.notFound(path: a)) { try await session.stat(a) }
        let renamed = try await session.stat(c)
        XCTAssertEqual(renamed.size, 5)
        await assertThrows(.notFound(path: a)) { try await session.rename(a, to: dir + "/d.txt") }
        await assertThrows(.notFound(path: missing)) { try await session.rename(c, to: missing + "/c.txt") }
        let other = f.path("other")
        try await session.createDirectory(other)
        try await session.rename(c, to: other + "/c.txt")
        let moved = try await session.stat(other + "/c.txt")
        XCTAssertEqual(moved.size, 5)
        await assertThrows(.alreadyExists(path: other)) { try await session.rename(dir, to: other) }

        // remove
        await assertThrows(.wrongKind(path: dir)) { try await session.removeFile(dir) }
        await assertThrows(.notFound(path: dir + "/none")) { try await session.removeFile(dir + "/none") }
        await assertThrows(.notEmpty(path: dir)) { try await session.removeDirectory(dir) }
        await assertThrows(.wrongKind(path: b)) { try await session.removeDirectory(b) }
        await assertThrows(.notFound(path: missing)) { try await session.removeDirectory(missing) }
        try await session.removeFile(b)
        try await session.removeDirectory(dir)
        await assertThrows(.notFound(path: dir)) { try await session.stat(dir) }
        XCTAssertTrue(session.isHealthy)
    }

    func testCaseOnlyRenames() async throws {
        let f = try makeFixture()
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.path("readme.txt")))
        try FileManager.default.createDirectory(atPath: f.path("folder"), withIntermediateDirectories: false)
        try Data("y".utf8).write(to: URL(fileURLWithPath: f.path("folder/inside.txt")))
        let session = try await connect(f)

        // On a case-insensitive volume (this one, by default) OpenSSH
        // refuses both of these outright.
        try await session.rename(f.path("readme.txt"), to: f.path("README.txt"))
        try await session.rename(f.path("folder"), to: f.path("Folder"))
        let names = Set(try await session.list(f.scratch).map(\.name))
        XCTAssertEqual(names, ["README.txt", "Folder"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.path("README.txt"))), Data("x".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.path("Folder/inside.txt"))), Data("y".utf8))

        // A different file under that name is still never overwritten.
        try Data("z".utf8).write(to: URL(fileURLWithPath: f.path("other.txt")))
        await assertThrows(.alreadyExists(path: f.path("README.txt"))) {
            try await session.rename(f.path("other.txt"), to: f.path("README.txt"))
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.path("README.txt"))), Data("x".utf8))
    }

    // MARK: - Symlinks and recursive removal

    func testSymlinksAreResolvedInListings() async throws {
        let f = try makeFixture()
        let fm = FileManager.default
        try fm.createDirectory(atPath: f.path("target-dir"), withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: f.path("target-dir/keep.txt")))
        try Data("abc".utf8).write(to: URL(fileURLWithPath: f.path("target.txt")))
        try fm.createDirectory(atPath: f.path("links"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: f.path("links/to-file"), withDestinationPath: "../target.txt")
        try fm.createSymbolicLink(atPath: f.path("links/to-dir"), withDestinationPath: "../target-dir")
        try fm.createSymbolicLink(atPath: f.path("links/dangling"), withDestinationPath: "../nowhere")
        let session = try await connect(f)

        let items = Dictionary(uniqueKeysWithValues: try await session.list(f.path("links")).map { ($0.name, $0) })
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items["to-file"]?.kind, .file)
        XCTAssertEqual(items["to-file"]?.size, 3)
        XCTAssertEqual(items["to-file"]?.path, f.path("links/to-file"))
        XCTAssertEqual(items["to-dir"]?.kind, .directory)
        XCTAssertEqual(items["dangling"]?.kind, .symlink)

        let unresolved = try await session.listUnresolved(f.path("links"))
        XCTAssertEqual(Set(unresolved.map(\.kind)), [.symlink])

        let followed = try await session.stat(f.path("links/to-file"))
        XCTAssertEqual(followed.kind, .file)
        await assertThrows(.notFound(path: f.path("links/dangling"))) { try await session.stat(f.path("links/dangling")) }

        let destination = f.localURL("through-link")
        try await session.download(f.path("links/to-file"), to: destination, progress: nil)
        XCTAssertEqual(try Data(contentsOf: destination), Data("abc".utf8))

        // Removing a link to a directory removes the link, not the directory.
        try await session.removeFile(f.path("links/to-dir"))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: f.path("links/to-dir")))
        XCTAssertTrue(fm.fileExists(atPath: f.path("target-dir/keep.txt")))
        try await session.removeFile(f.path("links/dangling"))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: f.path("links/dangling")))
    }

    func testRemoveRecursivelyDeletesATreeButNeverFollowsSymlinks() async throws {
        let f = try makeFixture()
        let fm = FileManager.default
        try fm.createDirectory(atPath: f.path("outside"), withIntermediateDirectories: false)
        try Data("precious".utf8).write(to: URL(fileURLWithPath: f.path("outside/precious.txt")))
        try makeTree(at: f.path("tree"))
        try fm.createSymbolicLink(atPath: f.path("tree/a/link-out"), withDestinationPath: "../../outside")
        try fm.createSymbolicLink(atPath: f.path("tree/dangling"), withDestinationPath: "nowhere")
        let session = try await connect(f)

        try await session.removeRecursively(f.path("tree"))
        XCTAssertFalse(fm.fileExists(atPath: f.path("tree")))
        XCTAssertTrue(fm.fileExists(atPath: f.path("outside/precious.txt")))
        try await session.removeRecursively(f.path("tree")) // already gone: fine

        // A symlink to a directory at the top: only the link goes.
        try fm.createSymbolicLink(atPath: f.path("shortcut"), withDestinationPath: "outside")
        try await session.removeRecursively(f.path("shortcut"))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: f.path("shortcut")))
        XCTAssertTrue(fm.fileExists(atPath: f.path("outside/precious.txt")))

        // A plain file.
        try await session.removeRecursively(f.path("outside/precious.txt"))
        XCTAssertFalse(fm.fileExists(atPath: f.path("outside/precious.txt")))

        // Through the pool, one control-lane step at a time.
        try makeTree(at: f.path("tree2"))
        let (pool, _) = makePool(f)
        try await pool.removeRecursively(f.path("tree2"))
        XCTAssertFalse(fm.fileExists(atPath: f.path("tree2")))
    }

    // MARK: - Transfers

    func testTwentyFiveMegabyteRoundTripThroughMakePool() async throws {
        let f = try makeFixture()
        let health = Recorder<ConnectionHealth>()
        let pool = try RemoteFileSystems.makePool(
            connection: f.env.connection(id: f.connectionID),
            credentials: f.credentials,
            knownHosts: f.knownHosts.store,
            onHealthChange: { health.append($0) }
        )
        addTeardownBlock { await pool.shutdown() }

        let size = 25 * Self.megabyte
        let data = try randomData(size)
        let expected = sha256(data)
        let remote = f.path("big.bin")

        let uploadProgress = ProgressRecorder()
        let uploaded = try await pool.upload(from: try f.writeLocal(data), to: remote, progress: uploadProgress.callback)
        XCTAssertEqual(uploaded.size, Int64(size))
        XCTAssertEqual(uploaded.kind, .file)
        assertMonotonic(uploadProgress.values, endingAt: Int64(size))
        XCTAssertEqual(sha256(try Data(contentsOf: URL(fileURLWithPath: remote))), expected, "server copy differs")

        let downloadProgress = ProgressRecorder()
        let destination = f.localURL("big.bin")
        let downloaded = try await pool.download(remote, to: destination, progress: downloadProgress.callback)
        XCTAssertEqual(downloaded.size, Int64(size))
        assertMonotonic(downloadProgress.values, endingAt: Int64(size))
        XCTAssertEqual(sha256(try Data(contentsOf: destination)), expected, "downloaded copy differs")

        let names = try await pool.list(f.scratch).map(\.name)
        XCTAssertEqual(names, ["big.bin"])
        XCTAssertEqual(health.values.map(label), ["online"])
        let current = await pool.health
        XCTAssertEqual(label(current), "online")
    }

    func testUploadOverAnExistingFileReplacesItAndKeepsItsPermissions() async throws {
        let f = try makeFixture()
        let target = f.path("doc.txt")
        try Data("old contents".utf8).write(to: URL(fileURLWithPath: target))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target)
        let session = try await connect(f)

        let replacement = try randomData(300_000)
        let item = try await session.upload(from: try f.writeLocal(replacement), to: target, progress: nil)
        XCTAssertEqual(item.size, 300_000)
        XCTAssertEqual(item.permissions, 0o640)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), replacement)

        // And an empty file over that.
        let emptied = try await session.upload(from: try f.writeLocal(Data()), to: target, progress: nil)
        XCTAssertEqual(emptied.size, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), Data())

        let names = try FileManager.default.contentsOfDirectory(atPath: f.scratch)
        XCTAssertEqual(names, ["doc.txt"], "temporary files left behind")
    }

    func testSavingThroughASymlinkChangesTheFileItPointsTo() async throws {
        let f = try makeFixture()
        let fm = FileManager.default
        try fm.createDirectory(atPath: f.path("real"), withIntermediateDirectories: true)
        let real = f.path("real/server.properties")
        try Data("motd=old".utf8).write(to: URL(fileURLWithPath: real))
        let link = f.path("server.properties")
        try fm.createSymbolicLink(atPath: link, withDestinationPath: "real/server.properties")
        let session = try await connect(f)

        let replacement = Data("motd=new".utf8)
        let item = try await session.upload(from: try f.writeLocal(replacement), to: link, progress: nil)
        XCTAssertEqual(item.path, RemotePath.normalize(link), "the item keeps the path it was saved at")
        XCTAssertEqual(item.size, Int64(replacement.count))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link), "real/server.properties", "the link survives")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: real)), replacement)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.path("real")), ["server.properties"], "temporary files left behind")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: f.scratch).sorted(), ["real", "server.properties"])
    }

    func testCancellingADownloadIsPromptAndThePoolCarriesOn() async throws {
        let f = try makeFixture()
        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory, maxTransferSessions: 1)
        let data = try randomData(32 * Self.megabyte)
        let remote = f.path("big.bin")
        try data.write(to: URL(fileURLWithPath: remote))

        let gate = CancelGate()
        let partial = f.localURL("partial.bin")
        let task = Task {
            try await pool.download(remote, to: partial, progress: { total in
                if total >= Int64(Self.megabyte) { gate.fire() }
            })
        }
        gate.arm(task)
        do {
            _ = try await task.value
            XCTFail("the download finished before it was cancelled")
        } catch {
            XCTAssertEqual(error as? RemoteError, .cancelled)
        }
        let firedAt = try XCTUnwrap(gate.firedAt)
        XCTAssertLessThan(ContinuousClock.now - firedAt, .seconds(2), "cancellation was not prompt")
        let partialSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber).intValue
        XCTAssertLessThan(partialSize, data.count)

        let full = f.localURL("full.bin")
        try await pool.download(remote, to: full, progress: nil)
        XCTAssertEqual(sha256(try Data(contentsOf: full)), sha256(data))
        let listing = try await pool.list(f.scratch)
        XCTAssertEqual(listing.map(\.name), ["big.bin"])
        // The cancelled session was closed and replaced; control has its own.
        XCTAssertEqual(factory.attempts, 3)
        XCTAssertFalse(factory.sessions.first?.isHealthy ?? true)
    }

    func testCancellingAnUploadKeepsTheOldFileAndCleansUpItsTemporary() async throws {
        let f = try makeFixture()
        let (pool, _) = makePool(f, maxTransferSessions: 1)
        let target = f.path("victim.bin")
        let old = Data("previous version".utf8)
        try old.write(to: URL(fileURLWithPath: target))
        let replacement = try randomData(32 * Self.megabyte)
        let source = try f.writeLocal(replacement)

        let gate = CancelGate()
        let task = Task {
            try await pool.upload(from: source, to: target, progress: { total in
                if total >= Int64(Self.megabyte) { gate.fire() }
            })
        }
        gate.arm(task)
        do {
            _ = try await task.value
            XCTFail("the upload finished before it was cancelled")
        } catch {
            XCTAssertEqual(error as? RemoteError, .cancelled)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), old, "a cancelled upload replaced the file")

        // The cancelled session can't clean up after itself; the pool
        // removes the temporary over the control session in the background.
        let cleaned = try await eventually {
            try await pool.list(f.scratch).map(\.name) == ["victim.bin"]
        }
        XCTAssertTrue(cleaned, "temporary still present: \((try? FileManager.default.contentsOfDirectory(atPath: f.scratch)) ?? [])")

        try await pool.upload(from: source, to: target, progress: nil)
        XCTAssertEqual(sha256(try Data(contentsOf: URL(fileURLWithPath: target))), sha256(replacement))
    }

    // MARK: - Deadlines (a server that stops answering)

    /// SIGSTOPs the sshd processes serving this test's own connection (found
    /// by its client port), so the TCP connection stays up but nothing
    /// answers: the half-open case only a deadline can catch.
    func testAStalledServerTripsTheMetadataDeadline() async throws {
        let f = try makeFixture()
        let before = try LocalSSHD.clientPorts(serverPort: f.env.port)
        let session = try await connect(f) {
            $0.metadataDeadline = .seconds(2)
            $0.transferIdleDeadline = .seconds(2)
        }
        let freezer = try ProcessFreezer(LocalSSHD.serverProcesses(serverPort: f.env.port, newSince: before))
        defer { freezer.thaw() }
        _ = try await session.stat(f.scratch)

        freezer.freeze()
        let start = ContinuousClock.now
        await assertThrows(.timedOut(operation: "stat")) { try await session.stat(f.scratch) }
        let elapsed = ContinuousClock.now - start
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1900))
        XCTAssertLessThan(elapsed, .seconds(6))
        XCTAssertFalse(session.isHealthy)
        do {
            _ = try await session.list(f.scratch)
            XCTFail("a dead session must refuse new requests")
        } catch is RemoteSessionClosedBeforeSending {
            // Nothing was sent, so the pool may resend it on a new session.
        }
    }

    /// Stalls the server mid-download: the transfer idle deadline trips and
    /// the pool retries once on a fresh connection, which completes.
    func testThePoolRetriesADownloadWhoseServerStalled() async throws {
        let f = try makeFixture()
        var configuration = f.configuration
        configuration.metadataDeadline = .seconds(2)
        configuration.transferIdleDeadline = .seconds(2)
        let factory = RecordingSFTPFactory(configuration: configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory, maxTransferSessions: 1)
        let data = try randomData(16 * Self.megabyte)
        let remote = f.path("big.bin")
        try data.write(to: URL(fileURLWithPath: remote))
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.path("small.txt")))

        // Warm the one transfer session so its connection can be found.
        let before = try LocalSSHD.clientPorts(serverPort: f.env.port)
        try await pool.download(f.path("small.txt"), to: f.localURL("small.txt"), progress: nil)
        let freezer = try ProcessFreezer(LocalSSHD.serverProcesses(serverPort: f.env.port, newSince: before))
        defer { freezer.thaw() }

        let destination = f.localURL("big.bin")
        let start = ContinuousClock.now
        let item = try await pool.download(remote, to: destination, progress: { total in
            if total > 0 { freezer.freeze() } // first attempt only; later calls are no-ops
        })
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(item.size, Int64(data.count))
        XCTAssertEqual(sha256(try Data(contentsOf: destination)), sha256(data))
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1900), "the first attempt should have stalled")
        XCTAssertEqual(factory.attempts, 2)
        XCTAssertFalse(factory.sessions.first?.isHealthy ?? true)
    }

    // MARK: - Concurrency

    func testSixtyFourMixedOperationsInParallelThroughThePool() async throws {
        let f = try makeFixture()
        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory)

        var seedDigests: [String: Data] = [:]
        for i in 0..<8 {
            let seed = try randomData(64 * 1024 + i)
            try seed.write(to: URL(fileURLWithPath: f.path("seed-\(i)")))
            seedDigests["seed-\(i)"] = sha256(seed)
            try Data("r\(i)".utf8).write(to: URL(fileURLWithPath: f.path("ren-\(i)")))
            try Data("d\(i)".utf8).write(to: URL(fileURLWithPath: f.path("del-\(i)")))
        }
        let digests = seedDigests

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<64 {
                let n = i / 8
                group.addTask {
                    switch i % 8 {
                    case 0:
                        let data = try randomData(200_000 + i)
                        let item = try await pool.upload(from: try f.writeLocal(data), to: f.path("up-\(i)"), progress: nil)
                        try check(item.size == Int64(data.count), "upload \(i) size")
                    case 1:
                        let destination = f.localURL("seed-\(n)-\(i)")
                        try await pool.download(f.path("seed-\(n)"), to: destination, progress: nil)
                        try check(sha256(try Data(contentsOf: destination)) == digests["seed-\(n)"], "download \(i) content")
                    case 2:
                        let item = try await pool.stat(f.path("seed-\(n)"))
                        try check(item.size == Int64(64 * 1024 + n), "stat \(i)")
                    case 3:
                        let names = Set(try await pool.list(f.scratch).map(\.name))
                        try check(names.isSuperset(of: digests.keys), "list \(i)")
                    case 4:
                        let item = try await pool.createDirectory(f.path("dir-\(i)"))
                        try check(item.kind == .directory, "createDirectory \(i)")
                    case 5:
                        let data = try randomData(Self.megabyte + i)
                        try await pool.upload(from: try f.writeLocal(data), to: f.path("big-\(i)"), progress: nil)
                    case 6:
                        try await pool.rename(f.path("ren-\(n)"), to: f.path("moved-\(n)"))
                    default:
                        try await pool.removeFile(f.path("del-\(n)"))
                    }
                }
            }
            try await group.waitForAll()
        }

        let names = Set(try await pool.list(f.scratch).map(\.name))
        var expected = Set(digests.keys)
        for i in 0..<64 {
            switch i % 8 {
            case 0: expected.insert("up-\(i)")
            case 4: expected.insert("dir-\(i)")
            case 5: expected.insert("big-\(i)")
            case 6: expected.insert("moved-\(i / 8)")
            default: break
            }
        }
        XCTAssertEqual(names, expected)
        XCTAssertLessThanOrEqual(factory.attempts, 3, "one control and at most two transfer sessions")
    }

    // MARK: - Authentication and host keys

    func testAnUnknownKeyOrAPasswordIsAnAuthenticationFailure() async throws {
        let f = try makeFixture()
        let stranger = try generateUnauthorizedKey(f)
        let isAuthFailure: (RemoteError) -> Bool = { if case .authenticationFailed = $0 { return true } else { return false } }
        await assertThrows(isAuthFailure) {
            try await self.connect(f, credentials: .privateKeyMaterial(pem: stranger, passphrase: nil))
        }
        // The test server only accepts public keys.
        await assertThrows(isAuthFailure) {
            try await self.connect(f, credentials: .password("not-the-password"))
        }
    }

    func testThePoolStopsTryingAfterAnAuthenticationFailureUntilReset() async throws {
        let f = try makeFixture()
        let stranger = try generateUnauthorizedKey(f)
        let fixed = OSAllocatedUnfairLock(initialState: false)
        let env = f.env
        let health = Recorder<ConnectionHealth>()
        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        let pool = RemoteSessionPool(
            factory: factory,
            credentials: {
                fixed.withLock { $0 } ? try env.credentials() : .privateKeyMaterial(pem: stranger, passphrase: nil)
            },
            onHealthChange: { health.append($0) }
        )
        addTeardownBlock { await pool.shutdown() }
        let isAuthFailure: (RemoteError) -> Bool = { if case .authenticationFailed = $0 { return true } else { return false } }

        await assertThrows(isAuthFailure) { try await pool.stat(f.scratch) }
        await assertThrows(isAuthFailure) { try await pool.list(f.scratch) }
        await assertThrows(isAuthFailure) { try await pool.download(f.scratch + "/x", to: f.localURL("x"), progress: nil) }
        XCTAssertEqual(factory.attempts, 1, "retried a rejected login")

        // The user fixes the key; the cooldown still holds until reset.
        fixed.withLock { $0 = true }
        await assertThrows(isAuthFailure) { try await pool.stat(f.scratch) }
        XCTAssertEqual(factory.attempts, 1)

        await pool.resetFailures()
        _ = try await pool.stat(f.scratch)
        XCTAssertEqual(factory.attempts, 2)
        XCTAssertEqual(health.values.map(label), ["authFailed", "unknown", "online"])
    }

    func testAChangedHostKeyIsRejected() async throws {
        let f = try makeFixture()
        let fake = "SHA256:not-the-real-key"
        try f.knownHosts.store.trust(KnownHost(
            connectionID: f.connectionID,
            fingerprintSHA256: fake,
            algorithm: "ssh-ed25519",
            host: f.env.host,
            port: f.env.port
        ))
        let isMismatch: (RemoteError) -> Bool = {
            if case .hostKeyMismatch(let expected, let actual) = $0 { return expected == fake && !actual.isEmpty } else { return false }
        }
        await assertThrows(isMismatch) { try await self.connect(f) }
        XCTAssertEqual(try f.knownHosts.store.host(for: f.connectionID)?.fingerprintSHA256, fake, "the trusted key was replaced")

        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory)
        await assertThrows(isMismatch) { try await pool.list(f.scratch) }
        await assertThrows(isMismatch) { try await pool.list(f.scratch) }
        XCTAssertEqual(factory.attempts, 1)
        let health = await pool.health
        XCTAssertEqual(health, .hostKeyMismatch)
    }

    func testTheFirstConnectTrustsTheHostKeyAndLaterOnesCheckIt() async throws {
        let f = try makeFixture()
        XCTAssertNil(try f.knownHosts.store.host(for: f.connectionID))
        let first = try await connect(f)
        XCTAssertTrue(first.trustedHostKeyOnFirstUse)
        let fingerprint = try XCTUnwrap(first.hostKeyFingerprint)
        XCTAssertEqual(try f.knownHosts.store.host(for: f.connectionID)?.fingerprintSHA256, fingerprint.sha256)

        let second = try await connect(f)
        XCTAssertFalse(second.trustedHostKeyOnFirstUse)
        XCTAssertEqual(second.hostKeyFingerprint, fingerprint)
    }

    // MARK: - Session lifecycle

    /// Citadel leaks a directory handle per listing, so sessions are retired
    /// after `maxDirectoryListings` and the pool connects a fresh one.
    func testSessionsAreRetiredAfterTheirListingBudget() async throws {
        let f = try makeFixture()
        var configuration = f.configuration
        configuration.maxDirectoryListings = 3
        let factory = RecordingSFTPFactory(configuration: configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory)

        for _ in 0..<7 {
            _ = try await pool.list(f.scratch)
        }
        XCTAssertEqual(factory.attempts, 3)
        let sessions = factory.sessions
        guard sessions.count == 3 else { return XCTFail("expected 3 sessions, got \(sessions.count)") }
        XCTAssertFalse(sessions[0].isReusable)
        XCTAssertTrue(sessions[2].isReusable)
        let closed = try await eventually { !sessions[0].isHealthy && !sessions[1].isHealthy }
        XCTAssertTrue(closed, "retired sessions were not closed")
    }

    func testShutdownClosesEverySessionAndRefusesLaterCalls() async throws {
        let f = try makeFixture()
        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        let pool = makePool(f, factory: factory)
        try Data("x".utf8).write(to: URL(fileURLWithPath: f.path("x.txt")))
        _ = try await pool.list(f.scratch)
        try await pool.download(f.path("x.txt"), to: f.localURL("x.txt"), progress: nil)
        XCTAssertEqual(factory.sessions.count, 2)

        await pool.shutdown()
        XCTAssertTrue(factory.sessions.allSatisfy { !$0.isHealthy })
        await assertThrows(.cancelled) { try await pool.stat(f.scratch) }
        await assertThrows(.cancelled) { try await pool.download(f.path("x.txt"), to: f.localURL("y.txt"), progress: nil) }
        XCTAssertEqual(factory.attempts, 2)
    }

    // MARK: - Fixture

    private struct Fixture: Sendable {
        let env: SFTPTestEnvironment
        let knownHosts: TestKnownHosts
        let connectionID: UUID
        /// Remote scratch directory; also a local path, as the server runs here.
        let scratch: String
        /// Local directory for transfer sources and destinations.
        let localDirectory: URL

        var configuration: SFTPSession.Configuration {
            SFTPSession.Configuration(connection: env.connection(id: connectionID))
        }

        var credentials: @Sendable () throws -> ResolvedCredentials {
            let env = env
            return { try env.credentials() }
        }

        func path(_ relative: String) -> String {
            RemotePath.normalize(scratch + "/" + relative)
        }

        func localURL(_ name: String) -> URL {
            localDirectory.appendingPathComponent(name)
        }

        func writeLocal(_ data: Data) throws -> URL {
            let url = localURL("src-\(UUID().uuidString)")
            try data.write(to: url)
            return url
        }
    }

    private func makeFixture() throws -> Fixture {
        let env = try SFTPTestEnvironment.load()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: env.root, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw XCTSkip("These tests set up fixtures directly in MOOR_TEST_SFTP_ROOT, so the server must run on this machine")
        }
        let scratch = env.makeScratchPath()
        try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: false)
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("moor-r1-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        let knownHosts = TestKnownHosts()
        addTeardownBlock {
            knownHosts.cleanup()
            try? FileManager.default.removeItem(at: localDirectory)
            // Only ever this test's own directory directly under ROOT.
            guard RemotePath.parent(of: scratch) == env.root,
                  RemotePath.filename(of: scratch).hasPrefix("moor-r1-") else { return }
            try? FileManager.default.removeItem(atPath: scratch)
        }
        return Fixture(env: env, knownHosts: knownHosts, connectionID: UUID(), scratch: scratch, localDirectory: localDirectory)
    }

    /// Connects a session that is closed when the test ends.
    private func connect(
        _ f: Fixture,
        credentials: ResolvedCredentials? = nil,
        _ configure: (inout SFTPSession.Configuration) -> Void = { _ in }
    ) async throws -> SFTPSession {
        var configuration = f.configuration
        configure(&configuration)
        let session = try await SFTPSession.connect(
            configuration: configuration,
            credentials: try credentials ?? f.env.credentials(),
            knownHosts: f.knownHosts.store
        )
        addTeardownBlock { await session.close(immediately: true) }
        return session
    }

    private func makePool(_ f: Fixture, factory: RecordingSFTPFactory, maxTransferSessions: Int = 2) -> RemoteSessionPool {
        let pool = RemoteSessionPool(
            factory: factory,
            credentials: f.credentials,
            configuration: RemoteSessionPool.Configuration(maxTransferSessions: maxTransferSessions)
        )
        addTeardownBlock { await pool.shutdown() }
        return pool
    }

    private func makePool(_ f: Fixture, maxTransferSessions: Int = 2) -> (RemoteSessionPool, RecordingSFTPFactory) {
        let factory = RecordingSFTPFactory(configuration: f.configuration, knownHosts: f.knownHosts.store)
        return (makePool(f, factory: factory, maxTransferSessions: maxTransferSessions), factory)
    }

    /// tree/{e.txt, empty/, a/{d.txt, b/c.txt}}
    private func makeTree(at root: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/empty", withIntermediateDirectories: false)
        try Data("c".utf8).write(to: URL(fileURLWithPath: root + "/a/b/c.txt"))
        try Data("d".utf8).write(to: URL(fileURLWithPath: root + "/a/d.txt"))
        try Data("e".utf8).write(to: URL(fileURLWithPath: root + "/e.txt"))
    }

    private func generateUnauthorizedKey(_ f: Fixture) throws -> String {
        let path = f.localURL("stranger_ed25519").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "moor-test-stranger", "-f", path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw XCTSkip("ssh-keygen failed") }
        return try String(contentsOfFile: path, encoding: .utf8)
    }

    private func assertMonotonic(_ values: [Int64], endingAt total: Int64, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(values.isEmpty, "no progress reported", file: file, line: line)
        XCTAssertEqual(values.last, total, file: file, line: line)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }, "progress went backwards", file: file, line: line)
    }

    private func eventually(timeout: Duration = .seconds(5), _ condition: () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try await condition()
    }
}

// MARK: - Helpers

private struct IntegrationCheckFailed: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw IntegrationCheckFailed(description: message) }
}

private func randomData(_ count: Int) throws -> Data {
    var data = Data(count: count)
    guard count > 0 else { return data }
    let status = data.withUnsafeMutableBytes { buffer -> OSStatus in
        guard let base = buffer.baseAddress else { return errSecParam }
        return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    guard status == errSecSuccess else { throw IntegrationCheckFailed(description: "SecRandomCopyBytes failed: \(status)") }
    return data
}

private func sha256(_ data: Data) -> Data {
    Data(SHA256.hash(data: data))
}

private func label(_ health: ConnectionHealth) -> String {
    switch health {
    case .unknown: return "unknown"
    case .online: return "online"
    case .offline: return "offline"
    case .authFailed: return "authFailed"
    case .hostKeyMismatch: return "hostKeyMismatch"
    }
}

final class Recorder<Value: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock<[Value]>(initialState: [])
    var values: [Value] { storage.withLock { $0 } }
    func append(_ value: Value) { storage.withLock { $0.append(value) } }
}

/// Cancels a task from inside its own progress callback, once.
private final class CancelGate: Sendable {
    private struct State {
        var task: Task<RemoteItem, Error>?
        var firedAt: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var firedAt: ContinuousClock.Instant? { state.withLock { $0.firedAt } }

    func arm(_ task: Task<RemoteItem, Error>) {
        state.withLock { $0.task = task }
    }

    func fire() {
        let task: Task<RemoteItem, Error>? = state.withLock { state in
            guard state.firedAt == nil, let task = state.task else { return nil }
            state.firedAt = .now
            return task
        }
        task?.cancel()
    }
}

/// Real SFTP sessions, recorded so tests can inspect them.
final class RecordingSFTPFactory: RemoteSessionFactory, Sendable {
    private struct State {
        var attempts = 0
        var sessions: [SFTPSession] = []
    }

    let configuration: SFTPSession.Configuration
    let knownHosts: KnownHostStore
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(configuration: SFTPSession.Configuration, knownHosts: KnownHostStore) {
        self.configuration = configuration
        self.knownHosts = knownHosts
    }

    /// Connect attempts, including failed ones.
    var attempts: Int { state.withLock { $0.attempts } }
    var sessions: [SFTPSession] { state.withLock { $0.sessions } }

    func makeSession(credentials: ResolvedCredentials) async throws -> any RemoteSession {
        state.withLock { $0.attempts += 1 }
        let session = try await SFTPSession.connect(configuration: configuration, credentials: credentials, knownHosts: knownHosts)
        state.withLock { $0.sessions.append(session) }
        return session
    }
}

/// Finds the sshd processes serving one of this process's connections.
enum LocalSSHD {
    private struct Socket {
        let pid: pid_t
        let local: String
        let remote: String
    }

    /// Local ports of this process's established connections to 127.0.0.1:`serverPort`.
    static func clientPorts(serverPort: Int) throws -> Set<Int> {
        let me = getpid()
        return Set(try sockets(serverPort: serverPort).compactMap { socket in
            guard socket.pid == me, port(of: socket.remote) == serverPort else { return nil }
            return port(of: socket.local)
        })
    }

    /// The server-side processes of the one connection this process opened
    /// since `before` was taken. Skips the test when that's ambiguous.
    static func serverProcesses(serverPort: Int, newSince before: Set<Int>) throws -> [pid_t] {
        let fresh = try clientPorts(serverPort: serverPort).subtracting(before)
        guard fresh.count == 1, let clientPort = fresh.first else {
            throw XCTSkip("couldn't identify this test's connection (\(fresh.count) new client ports)")
        }
        let me = getpid()
        let pids = Set(try sockets(serverPort: serverPort).compactMap { socket -> pid_t? in
            guard socket.pid != me, port(of: socket.local) == serverPort, port(of: socket.remote) == clientPort else { return nil }
            return socket.pid
        })
        guard !pids.isEmpty else { throw XCTSkip("couldn't find the sshd process for client port \(clientPort)") }
        return pids.sorted()
    }

    private static func sockets(serverPort: Int) throws -> [Socket] {
        let output = try run("/usr/sbin/lsof", ["-nP", "-iTCP@127.0.0.1:\(serverPort)", "-sTCP:ESTABLISHED", "-Fpn"])
        var result: [Socket] = []
        var pid: pid_t?
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") {
                pid = pid_t(line.dropFirst())
            } else if line.hasPrefix("n"), let pid {
                let ends = line.dropFirst().components(separatedBy: "->")
                if ends.count == 2 {
                    result.append(Socket(pid: pid, local: ends[0], remote: ends[1]))
                }
            }
        }
        return result
    }

    private static func port(of endpoint: String) -> Int? {
        endpoint.split(separator: ":").last.flatMap { Int($0) }
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// SIGSTOP/SIGCONT for a fixed set of sshd processes. Refuses (skips the
/// test) unless every pid is an sshd process; `thaw()` is idempotent and
/// must be called on every path (use `defer`).
final class ProcessFreezer: Sendable {
    private let pids: [pid_t]
    private let frozen = OSAllocatedUnfairLock(initialState: false)

    init(_ pids: [pid_t]) throws {
        for pid in pids {
            let name = try LocalSSHD.run("/bin/ps", ["-o", "comm=", "-p", String(pid)])
            guard name.contains("sshd") else {
                throw XCTSkip("process \(pid) is \(name.trimmingCharacters(in: .whitespacesAndNewlines)), not sshd")
            }
        }
        self.pids = pids
    }

    /// Stops the processes the first time it's called.
    func freeze() {
        let first = frozen.withLock { wasFrozen -> Bool in
            defer { wasFrozen = true }
            return !wasFrozen
        }
        guard first else { return }
        for pid in pids { kill(pid, SIGSTOP) }
    }

    func thaw() {
        for pid in pids { kill(pid, SIGCONT) }
    }
}
