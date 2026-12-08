import XCTest
@preconcurrency import Citadel
import NIOCore
@testable import MoorCore

final class RemoteErrorClassifierTests: XCTestCase {
    private func op(_ error: any Error) -> RemoteError {
        RemoteErrorClassifier.classify(error, operation: "stat", path: "/p")
    }

    private func connect(_ error: any Error) -> RemoteError {
        RemoteErrorClassifier.classifyConnect(error, endpoint: "h:22")
    }

    private func isOther(_ error: RemoteError) -> Bool {
        if case .other = error { return true }
        return false
    }

    private func isConnectionLost(_ error: RemoteError) -> Bool {
        if case .connectionLost = error { return true }
        return false
    }

    private func isUnreachable(_ error: RemoteError) -> Bool {
        if case .unreachable = error { return true }
        return false
    }

    private func isAuth(_ error: RemoteError) -> Bool {
        if case .authenticationFailed = error { return true }
        return false
    }

    func testRemoteErrorsPassThrough() {
        XCTAssertEqual(op(RemoteError.notEmpty(path: "/x")), .notEmpty(path: "/x"))
        XCTAssertEqual(connect(RemoteError.authenticationFailed("no")), .authenticationFailed("no"))
    }

    func testCancellation() {
        XCTAssertEqual(op(CancellationError()), .cancelled)
        XCTAssertEqual(connect(CancellationError()), .cancelled)
    }

    func testSFTPStatusCodes() {
        func status(_ code: SFTPStatusCode, _ message: String = "") -> RemoteError {
            RemoteErrorClassifier.remoteError(forStatus: code, message: message, operation: "op", path: "/p")
        }
        XCTAssertEqual(status(.noSuchFile), .notFound(path: "/p"))
        XCTAssertEqual(status(.permissionDenied), .permissionDenied(path: "/p"))
        XCTAssertTrue(isOther(status(.failure, "Failure")))
        XCTAssertEqual(status(.failure, "No space left on device"), .noSpace(path: "/p"))
        XCTAssertEqual(status(.failure, "Disk quota exceeded"), .noSpace(path: "/p"))
        XCTAssertTrue(isConnectionLost(status(.connectionLost)))
        XCTAssertTrue(isConnectionLost(status(.noConnection)))
        XCTAssertTrue(isOther(status(.unsupportedOperation)))
        XCTAssertTrue(isOther(status(.badMessage)))
        XCTAssertEqual(status(.unknown(10)), .notFound(path: "/p"))
        XCTAssertEqual(status(.unknown(11)), .alreadyExists(path: "/p"))
        XCTAssertEqual(status(.unknown(12)), .permissionDenied(path: "/p"))
        XCTAssertEqual(status(.unknown(14)), .noSpace(path: "/p"))
        XCTAssertEqual(status(.unknown(15)), .noSpace(path: "/p"))
        XCTAssertEqual(status(.unknown(18)), .notEmpty(path: "/p"))
        XCTAssertEqual(status(.unknown(19)), .wrongKind(path: "/p"))
        XCTAssertEqual(status(.unknown(24)), .wrongKind(path: "/p"))
        XCTAssertTrue(isOther(status(.unknown(99))))
    }

    func testCitadelSFTPErrors() {
        XCTAssertTrue(isConnectionLost(op(Citadel.SFTPError.connectionClosed)))
        XCTAssertTrue(op(Citadel.SFTPError.connectionClosed).invalidatesSession)
        XCTAssertEqual(op(Citadel.SFTPError.missingResponse), .timedOut(operation: "stat"))
        XCTAssertTrue(isConnectionLost(op(Citadel.SFTPError.noResponseTarget)))
        XCTAssertTrue(isOther(op(Citadel.SFTPError.invalidResponse)))
        XCTAssertTrue(isOther(op(Citadel.SFTPError.fileHandleInvalid)))
        XCTAssertTrue(isOther(op(Citadel.SFTPError.unsupportedVersion(.unsupported(6)))))
        XCTAssertTrue(isUnreachable(connect(Citadel.SFTPError.connectionClosed)))
        XCTAssertTrue(isUnreachable(connect(Citadel.SFTPError.missingResponse)))
    }

    func testNIOChannelErrors() {
        for error in [ChannelError.ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed] {
            XCTAssertTrue(isConnectionLost(op(error)), "\(error)")
            XCTAssertTrue(isUnreachable(connect(error)), "\(error)")
        }
        XCTAssertTrue(isUnreachable(op(ChannelError.connectTimeout(.seconds(10)))))
        XCTAssertTrue(isUnreachable(connect(ChannelError.connectTimeout(.seconds(10)))))
    }

    func testIOErrors() {
        for code in [ECONNRESET, EPIPE, ENOTCONN, ECONNABORTED, ETIMEDOUT] {
            XCTAssertTrue(isConnectionLost(op(IOError(errnoCode: code, reason: "read"))), "errno \(code)")
            XCTAssertTrue(isUnreachable(connect(IOError(errnoCode: code, reason: "read"))), "errno \(code)")
        }
        for code in [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN] {
            XCTAssertTrue(isUnreachable(op(IOError(errnoCode: code, reason: "connect"))), "errno \(code)")
        }
        XCTAssertTrue(isConnectionLost(op(POSIXError(.ECONNRESET))))
        XCTAssertTrue(isUnreachable(op(NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)))))
        XCTAssertTrue(isUnreachable(op(SocketAddressError.unknown(host: "nope.invalid", port: 22))))
    }

    func testAuthenticationErrors() {
        XCTAssertTrue(isAuth(connect(SSHClientError.allAuthenticationOptionsFailed)))
        XCTAssertTrue(isAuth(connect(SSHClientError.unsupportedPasswordAuthentication)))
        XCTAssertTrue(isAuth(connect(SSHClientError.unsupportedPrivateKeyAuthentication)))
        XCTAssertTrue(isAuth(connect(CitadelError.unauthorized)))
        XCTAssertTrue(isAuth(connect(SSHAuthBuildError.wrongPassphrase)))
        XCTAssertTrue(isAuth(connect(SSHAuthBuildError.cannotReadKeyFile(path: "/k"))))
        XCTAssertTrue(isAuth(connect(KeychainError.itemNotFound)))
        XCTAssertFalse(isAuth(connect(KeychainError.unexpectedStatus(-25308))))
        XCTAssertTrue(isUnreachable(connect(SSHClientError.channelCreationFailed)))
        XCTAssertTrue(isConnectionLost(op(SSHClientError.channelCreationFailed)))
    }

    func testHostKeyMismatch() {
        let known = KnownHost(connectionID: UUID(), fingerprintSHA256: "SHA256:old", algorithm: "ssh-ed25519", host: "h", port: 22)
        let error = HostKeyMismatchError(
            connectionID: known.connectionID,
            expected: known,
            actual: HostKeyFingerprint(algorithm: "ssh-ed25519", sha256: "SHA256:new")
        )
        XCTAssertEqual(connect(error), .hostKeyMismatch(expected: "SHA256:old", actual: "SHA256:new"))
        XCTAssertEqual(op(error), .hostKeyMismatch(expected: "SHA256:old", actual: "SHA256:new"))
    }

    func testLocalFileAndUnknownErrors() {
        XCTAssertTrue(isOther(op(CocoaError(.fileWriteOutOfSpace))))
        struct Weird: Error {}
        XCTAssertTrue(isOther(op(Weird())))
        XCTAssertTrue(isUnreachable(connect(Weird())))
    }

    func testTransientAndSessionFlags() {
        XCTAssertTrue(op(ChannelError.eof).isTransient)
        XCTAssertTrue(op(ChannelError.eof).invalidatesSession)
        XCTAssertFalse(connect(ChannelError.eof).invalidatesSession, "no session existed")
        XCTAssertFalse(connect(SSHClientError.allAuthenticationOptionsFailed).isTransient)
    }

    /// A refused TCP connect, end to end through Citadel and NIO.
    func testRealConnectionRefusedIsUnreachable() async throws {
        let config = SFTPSession.Configuration(connectionID: UUID(), host: "127.0.0.1", port: 1, username: "nobody")
        let known = TestKnownHosts()
        defer { known.cleanup() }
        let start = ContinuousClock.now
        await assertThrows({ if case .unreachable = $0 { return true }; return false }) {
            try await SFTPSession.connect(configuration: config, credentials: .password("x"), knownHosts: known.store)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    func testUnsupportedCredentialsFailBeforeConnecting() async throws {
        let config = SFTPSession.Configuration(connectionID: UUID(), host: "127.0.0.1", port: 1, username: "nobody")
        let known = TestKnownHosts()
        defer { known.cleanup() }
        await assertThrows({ if case .authenticationFailed = $0 { return true }; return false }) {
            try await SFTPSession.connect(
                configuration: config,
                credentials: .privateKeyMaterial(pem: "not a key", passphrase: nil),
                knownHosts: known.store
            )
        }
    }
}
