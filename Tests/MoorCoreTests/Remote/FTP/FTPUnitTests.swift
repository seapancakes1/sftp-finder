import XCTest
@testable import MoorCore

final class FTPMachineListingTests: XCTestCase {
    func testParsesFileLine() throws {
        let e = try XCTUnwrap(FTPMachineListing.parseLine("type=file;size=1234;modify=20240131235959;UNIX.mode=0644; report.pdf"))
        XCTAssertEqual(e.name, "report.pdf")
        XCTAssertEqual(e.kind, .file)
        XCTAssertEqual(e.size, 1234)
        XCTAssertEqual(e.permissions, 0o644)
        XCTAssertEqual(e.modifiedAt, Date(timeIntervalSince1970: 1_706_745_599))
    }

    func testNameKeepsSpacesAndSpecialCharacters() throws {
        let e = try XCTUnwrap(FTPMachineListing.parseLine("Type=DIR;Size=0;Modify=20240101000000; my folder #1 (100%) é"))
        XCTAssertEqual(e.name, "my folder #1 (100%) é")
        XCTAssertEqual(e.kind, .directory, "fact names and values are case-insensitive")
    }

    func testPseudoEntriesAndDotsAreSkipped() {
        XCTAssertNil(FTPMachineListing.parseLine("type=cdir;modify=20240101000000; ."))
        XCTAssertNil(FTPMachineListing.parseLine("type=pdir;modify=20240101000000; .."))
        XCTAssertNil(FTPMachineListing.parseLine("type=dir;modify=20240101000000; ."))
        XCTAssertNil(FTPMachineListing.parseLine("type=dir;modify=20240101000000; .."))
    }

    func testMalformedLinesAreSkipped() {
        XCTAssertNil(FTPMachineListing.parseLine(""))
        XCTAssertNil(FTPMachineListing.parseLine("   "))
        XCTAssertNil(FTPMachineListing.parseLine("no-space-here"))
        XCTAssertNil(FTPMachineListing.parseLine("size=12;modify=20240101000000; no-type.txt"))
    }

    func testSymlinkAndOtherTypes() throws {
        let link = try XCTUnwrap(FTPMachineListing.parseLine("type=OS.unix=slink:/target;size=6; link"))
        XCTAssertEqual(link.kind, .symlink)
        XCTAssertTrue(link.isSymlink)
        let link2 = try XCTUnwrap(FTPMachineListing.parseLine("type=OS.unix=symlink;size=6; link2"))
        XCTAssertEqual(link2.kind, .symlink)
        let other = try XCTUnwrap(FTPMachineListing.parseLine("type=OS.unix=sock;size=0; s"))
        XCTAssertEqual(other.kind, .other)
    }

    func testMissingOptionalFacts() throws {
        let e = try XCTUnwrap(FTPMachineListing.parseLine("type=file; bare"))
        XCTAssertEqual(e.size, 0)
        XCTAssertNil(e.modifiedAt)
        XCTAssertNil(e.permissions)
    }

    func testSizdUsedForDirectories() throws {
        let e = try XCTUnwrap(FTPMachineListing.parseLine("type=dir;sizd=4096; d"))
        XCTAssertEqual(e.size, 4096)
    }

    func testTimestampFractionAndInvalid() {
        XCTAssertEqual(FTPMachineListing.parseTimestamp("19700101000001.789"), Date(timeIntervalSince1970: 1))
        XCTAssertNil(FTPMachineListing.parseTimestamp("2024"))
        XCTAssertNil(FTPMachineListing.parseTimestamp("2024010100000x"))
    }

    func testPermissionsKeepOnlyPermissionBits() throws {
        let e = try XCTUnwrap(FTPMachineListing.parseLine("type=file;UNIX.mode=104755; x"))
        XCTAssertEqual(e.permissions, 0o4755)
    }

    func testParseBodyWithCRLF() {
        let body = "type=cdir;modify=20240101000000; .\r\ntype=file;size=1; a\r\ntype=dir; b\r\n\r\n"
        let entries = FTPMachineListing.parse(body)
        XCTAssertEqual(entries.map(\.name), ["a", "b"])
    }

    func testMLSTReplyExtraction() {
        let lines = ["250- Listing /dir one", " type=dir;size=96;modify=20261208062308;UNIX.mode=0755; /dir one", "250 End"]
        let e = FTPMachineListing.parseMLSTReply(lines)
        XCTAssertEqual(e?.kind, .directory)
        XCTAssertEqual(e?.size, 96)
        XCTAssertNil(FTPMachineListing.parseMLSTReply(["250 OK"]))
    }
}

final class FTPPathEncodingTests: XCTestCase {
    func testURLPathEscapesReservedCharacters() {
        XCTAssertEqual(FTPPathEncoding.urlPath("/a b/c#d%e?f.txt"), "/a%20b/c%23d%25e%3Ff.txt")
    }

    func testURLPathEscapesUnicode() {
        XCTAssertEqual(FTPPathEncoding.urlPath("/caf\u{E9}"), "/caf%C3%A9")
    }

    func testRootAndDirectorySuffix() {
        XCTAssertEqual(FTPPathEncoding.urlPath("/"), "/")
        XCTAssertEqual(FTPPathEncoding.urlPath("/", directory: true), "/")
        XCTAssertEqual(FTPPathEncoding.urlPath("/a/b", directory: true), "/a/b/")
    }

    func testFullURLAndIPv6Host() {
        XCTAssertEqual(FTPPathEncoding.url(scheme: "ftps", host: "example.com", path: "/x y"), "ftps://example.com/x%20y")
        XCTAssertEqual(FTPPathEncoding.url(scheme: "ftp", host: "::1", path: "/"), "ftp://[::1]/")
    }

    func testCommandArgumentIsLoginRelative() {
        XCTAssertEqual(FTPPathEncoding.commandArgument("/a b/c#d%e"), "a b/c#d%e")
        XCTAssertEqual(FTPPathEncoding.commandArgument("/"), ".")
    }

    func testControlCharactersAreNotSendable() {
        XCTAssertTrue(FTPPathEncoding.isSendable("/fine name"))
        XCTAssertFalse(FTPPathEncoding.isSendable("/evil\r\nDELE x"))
        XCTAssertFalse(FTPPathEncoding.isSendable("/nul\0"))
    }
}

final class FTPErrorClassifierTests: XCTestCase {
    private func failure(_ code: Int32, reply: Int = 0, connected: Bool = true, message: String = "msg") -> CurlFailure {
        CurlFailure(code: code, responseCode: reply, message: message, connected: connected)
    }

    private func classify(_ f: CurlFailure, intent: FTPErrorClassifier.Intent = .read) -> RemoteError {
        FTPErrorClassifier.classify(f, path: "/p", intent: intent, operation: "op")
    }

    func testCancelled() {
        XCTAssertEqual(classify(failure(CurlCode.abortedByCallback)), .cancelled)
    }

    func testUnreachable() {
        XCTAssertEqual(classify(failure(CurlCode.couldntResolveHost, connected: false, message: "dns")), .unreachable("dns"))
        XCTAssertEqual(classify(failure(CurlCode.couldntConnect, connected: false, message: "refused")), .unreachable("refused"))
    }

    func testDataConnectionFailureAfterLoginIsConnectionLost() {
        guard case .connectionLost = classify(failure(CurlCode.couldntConnect, connected: true)) else {
            return XCTFail("expected connectionLost")
        }
    }

    func testAuth() {
        guard case .authenticationFailed = classify(failure(CurlCode.loginDenied, reply: 530)) else {
            return XCTFail("expected authenticationFailed")
        }
        guard case .authenticationFailed = classify(failure(CurlCode.quoteError, reply: 530)) else {
            return XCTFail("expected authenticationFailed")
        }
    }

    func testTimeouts() {
        XCTAssertEqual(classify(failure(CurlCode.operationTimedOut)), .timedOut(operation: "op"))
        XCTAssertEqual(classify(failure(CurlCode.operationTimedOut, connected: false)), .unreachable("Connection timed out"))
    }

    func testConnectionLost() {
        for code in [CurlCode.sendError, CurlCode.recvError, CurlCode.gotNothing, CurlCode.partialFile] {
            guard case .connectionLost = classify(failure(code)) else {
                return XCTFail("code \(code) should be connectionLost")
            }
        }
        guard case .connectionLost = classify(failure(CurlCode.quoteError, reply: 421)) else {
            return XCTFail("421 should be connectionLost")
        }
    }

    func testReply550DependsOnIntent() {
        let f = failure(CurlCode.quoteError, reply: 550)
        XCTAssertEqual(classify(f, intent: .read), .notFound(path: "/p"))
        XCTAssertEqual(classify(f, intent: .write), .permissionDenied(path: "/p"))
        XCTAssertEqual(classify(failure(CurlCode.remoteAccessDenied, reply: 550), intent: .write), .notFound(path: "/p"),
                       "a failed CWD means the folder is missing")
        XCTAssertEqual(classify(failure(CurlCode.remoteFileNotFound, reply: 550)), .notFound(path: "/p"))
    }

    func testNoSpace() {
        XCTAssertEqual(classify(failure(CurlCode.uploadFailed, reply: 552), intent: .write), .noSpace(path: "/p"))
        XCTAssertEqual(classify(failure(CurlCode.uploadFailed, reply: 452), intent: .write), .noSpace(path: "/p"))
    }

    func testLocalDiskFull() {
        var f = failure(CurlCode.writeError)
        f.localError = "full"
        f.localOutOfSpace = true
        XCTAssertEqual(classify(f), .noSpace(path: "/p"))
    }

    func testTLSFailuresAreOtherWithMessage() {
        for code in [CurlCode.sslConnectError, CurlCode.peerFailedVerification, CurlCode.useSSLFailed] {
            guard case .other(let message) = classify(failure(code, message: "bad cert")) else {
                return XCTFail("code \(code) should be .other")
            }
            XCTAssertTrue(message.contains("bad cert"))
        }
    }

    func testUnsupportedCommandDetection() {
        XCTAssertTrue(FTPErrorClassifier.isUnsupportedCommand(failure(CurlCode.couldntRetrieve, reply: 500)))
        XCTAssertTrue(FTPErrorClassifier.isUnsupportedCommand(failure(CurlCode.quoteError, reply: 502)))
        XCTAssertFalse(FTPErrorClassifier.isUnsupportedCommand(failure(CurlCode.quoteError, reply: 550)))
        XCTAssertFalse(FTPErrorClassifier.isUnsupportedCommand(failure(CurlCode.recvError, reply: 500)))
    }
}

final class AsyncSemaphoreTests: XCTestCase {
    private actor Counter {
        var current = 0
        var peak = 0
        func enter() { current += 1; peak = max(peak, current) }
        func leave() { current -= 1 }
    }

    func testNeverExceedsLimit() async throws {
        let semaphore = AsyncSemaphore(value: 2)
        let counter = Counter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await semaphore.acquire()
                    await counter.enter()
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    await counter.leave()
                    await semaphore.release()
                }
            }
            try await group.waitForAll()
        }
        let peak = await counter.peak
        XCTAssertEqual(peak, 2)
    }

    func testCancelledWaiterLeavesQueue() async throws {
        let semaphore = AsyncSemaphore(value: 1)
        try await semaphore.acquire()
        let waiter = Task { try await semaphore.acquire() }
        try await Task.sleep(nanoseconds: 50_000_000)
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("cancelled waiter should throw")
        } catch is CancellationError {}
        // The permit must still be usable by the next caller.
        await semaphore.release()
        try await semaphore.acquire()
        await semaphore.release()
    }
}
