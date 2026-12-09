import Foundation
@preconcurrency import Citadel
import NIOCore
import NIOPosix
import NIOSSH

/// Maps errors from Citadel, SwiftNIO, NIOSSH, Foundation and Moor's own
/// credential code onto `RemoteError`, the only error `RemoteFileSystem`
/// implementations may throw. Classification is by concrete type and
/// numeric code; the single string heuristic is noted below.
///
/// There are two entry points. `classify(_:operation:path:)` is for errors
/// raised while a session exists. `classifyConnect(_:endpoint:)` is for
/// errors raised while establishing one: every transport, timeout or
/// handshake failure there becomes `.unreachable`, because no session was
/// lost, none was ever made.
///
/// | Source error                                                     | During an operation                  | During connect        |
/// |------------------------------------------------------------------|--------------------------------------|-----------------------|
/// | `RemoteError`                                                    | unchanged                            | unchanged             |
/// | `CancellationError`                                              | `.cancelled`                         | `.cancelled`          |
/// | `HostKeyMismatchError` (Moor TOFU validator)                     | `.hostKeyMismatch`                   | `.hostKeyMismatch`    |
/// | Citadel `InvalidHostKey`                                         | `.hostKeyMismatch`                   | `.hostKeyMismatch`    |
/// | `SSHAuthBuildError` (missing/unreadable/undecryptable key)       | `.authenticationFailed`              | `.authenticationFailed` |
/// | `KeychainError.itemNotFound`                                     | `.authenticationFailed`              | `.authenticationFailed` |
/// | `KeychainError` (other)                                          | `.other`                             | `.other`              |
/// | Citadel `SSHClientError.allAuthenticationOptionsFailed`,          |                                      |                       |
/// |   `.unsupportedPassword/PrivateKey/HostBasedAuthentication`      | `.authenticationFailed`              | `.authenticationFailed` |
/// | Citadel `AuthenticationFailed`, `CitadelError.unauthorized`       | `.authenticationFailed`              | `.authenticationFailed` |
/// | NIOSSH `.invalidUserAuthSignature`                               | `.authenticationFailed`              | `.authenticationFailed` |
/// | SFTP status `NO_SUCH_FILE` (2), v6 `NO_SUCH_PATH` (10)           | `.notFound(path)`                    | –                     |
/// | SFTP status `PERMISSION_DENIED` (3), v6 `WRITE_PROTECT` (12),    |                                      |                       |
/// |   `CANNOT_DELETE` (22)                                           | `.permissionDenied(path)`            | –                     |
/// | SFTP status `FAILURE` (4)                                        | `.other`, or `.noSpace` if the server message says so (*) ; the caller disambiguates (see below) | – |
/// | SFTP v6 `FILE_ALREADY_EXISTS` (11)                               | `.alreadyExists(path)`               | –                     |
/// | SFTP v6 `NO_SPACE_ON_FILESYSTEM` (14), `QUOTA_EXCEEDED` (15)     | `.noSpace(path)`                     | –                     |
/// | SFTP v6 `DIR_NOT_EMPTY` (18)                                     | `.notEmpty(path)`                    | –                     |
/// | SFTP v6 `NOT_A_DIRECTORY` (19), `FILE_IS_A_DIRECTORY` (24)       | `.wrongKind(path)`                   | –                     |
/// | SFTP status `NO_CONNECTION` (6), `CONNECTION_LOST` (7)           | `.connectionLost`                    | `.unreachable`        |
/// | SFTP status `OP_UNSUPPORTED` (8), `BAD_MESSAGE` (5), `EOF`, others | `.other`                           | `.other`              |
/// | Citadel `SFTPError.errorStatus(status)`                          | as the status                        | as the status         |
/// | Citadel `SFTPError.connectionClosed`                             | `.connectionLost`                    | `.unreachable`        |
/// | Citadel `SFTPError.missingResponse` (subsystem open timed out)   | `.timedOut(operation)`               | `.unreachable`        |
/// | Citadel `SFTPError.noResponseTarget/.unknownMessage/.invalidPayload` | `.connectionLost` (stream desync) | `.unreachable`        |
/// | Citadel `SFTPError.invalidResponse/.fileHandleInvalid`           | `.other`                             | `.unreachable`        |
/// | Citadel `SFTPError.unsupportedVersion`                           | `.other`                             | `.unreachable`        |
/// | Citadel `SSHClientError.channelCreationFailed`, `CitadelError` (transport crypto) | `.connectionLost`   | `.unreachable`        |
/// | NIO `ChannelError.ioOnClosedChannel/.alreadyClosed/.eof/.outputClosed/.inputClosed` | `.connectionLost` | `.unreachable`     |
/// | NIO `ChannelError.connectTimeout` (TCP connect or Citadel's 10 s login timeout) | `.unreachable`           | `.unreachable`        |
/// | NIO `ChannelError.writeHostUnreachable`                          | `.unreachable`                       | `.unreachable`        |
/// | NIO `IOError` / `POSIXError` ECONNRESET, EPIPE, ENOTCONN, ECONNABORTED, ESHUTDOWN, ETIMEDOUT | `.connectionLost` | `.unreachable` |
/// | NIO `IOError` / `POSIXError` ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL | `.unreachable` | `.unreachable` |
/// | NIO `NIOConnectionError` (DNS or every address refused)          | `.unreachable`                       | `.unreachable`        |
/// | NIO `SocketAddressError`                                         | `.unreachable`                       | `.unreachable`        |
/// | NIOSSH `NIOSSHError` (any other type: kex, protocol, tcpShutdown…) | `.connectionLost`                  | `.unreachable`        |
/// | Foundation `CocoaError` (local file I/O)                         | `.other` ("Local file …")            | `.other`              |
/// | Anything else                                                    | `.other`                             | `.unreachable`        |
///
/// (*) SFTP v3 has no "disk full" code; OpenSSH reports ENOSPC/EDQUOT as
/// `FAILURE`. Some servers (ProFTPD mod_sftp, some appliances) put the
/// strerror text in the status message, so a `FAILURE` whose message says
/// "no space", "quota" or "disk full" becomes `.noSpace`. This is the only
/// string match in the classifier.
///
/// `FAILURE` is deliberately not resolved here: what it means depends on
/// the request (mkdir on an existing path, rmdir on a non-empty directory,
/// rename onto an existing target, unlink of a directory on Linux all
/// produce it on OpenSSH). `SFTPSession` disambiguates those with a
/// follow-up stat/list and throws `.alreadyExists`, `.notEmpty` or
/// `.wrongKind`. Likewise OpenSSH reports ENOTDIR as `NO_SUCH_FILE`, so a
/// `.notFound` from list/rmdir is re-checked to tell `.wrongKind` apart.
public enum RemoteErrorClassifier {
    /// Errors raised while a session exists.
    public static func classify(_ error: any Error, operation: String, path: String) -> RemoteError {
        if let closed = error as? RemoteSessionClosedBeforeSending { return .connectionLost(closed.reason) }
        switch category(of: error, operation: operation, path: path) {
        case .remote(let remote): return remote
        case .transport(let message): return .connectionLost(message)
        case .timeout: return .timedOut(operation: operation)
        case .unreachable(let message): return .unreachable(message)
        case .unknown(let message): return .other(message)
        }
    }

    /// Errors raised while establishing a session to `endpoint` ("host:port").
    public static func classifyConnect(_ error: any Error, endpoint: String) -> RemoteError {
        switch category(of: error, operation: "connect", path: "/") {
        case .remote(let remote):
            switch remote {
            case .connectionLost(let message): return .unreachable("\(endpoint): \(message)")
            case .timedOut: return .unreachable("\(endpoint): timed out")
            default: return remote
            }
        case .transport(let message), .unreachable(let message):
            return .unreachable("\(endpoint): \(message)")
        case .timeout:
            return .unreachable("\(endpoint): timed out")
        case .unknown(let message):
            return .unreachable("\(endpoint): \(message)")
        }
    }

    /// Maps one SFTP status code. `FAILURE` stays generic; see the type doc.
    public static func remoteError(forStatus code: SFTPStatusCode, message: String, operation: String, path: String) -> RemoteError {
        switch code {
        case .noSuchFile:
            return .notFound(path: path)
        case .permissionDenied:
            return .permissionDenied(path: path)
        case .failure:
            let lowered = message.lowercased()
            if lowered.contains("no space") || lowered.contains("quota") || lowered.contains("disk full") {
                return .noSpace(path: path)
            }
            return .other(describe(operation: operation, path: path, detail: message.isEmpty ? "the server reported a failure" : message))
        case .noConnection, .connectionLost:
            return .connectionLost("server reported \(code.debugDescription) during \(operation)")
        case .unsupportedOperation:
            return .other("The server doesn't support \(operation) (\(path))")
        case .badMessage, .eof, .ok:
            return .other(describe(operation: operation, path: path, detail: "\(code.debugDescription) \(message)"))
        case .unknown(let raw):
            // Codes from SFTP v4-v6 (draft-ietf-secsh-filexfer-13 §9.1) that
            // some v3 servers send anyway.
            switch raw {
            case 10: return .notFound(path: path)
            case 11: return .alreadyExists(path: path)
            case 12, 22: return .permissionDenied(path: path)
            case 14, 15: return .noSpace(path: path)
            case 18: return .notEmpty(path: path)
            case 19, 24: return .wrongKind(path: path)
            default: return .other(describe(operation: operation, path: path, detail: "status \(raw) \(message)"))
            }
        }
    }

    // MARK: - Internals

    private enum Category {
        case remote(RemoteError)
        case transport(String)
        case timeout
        case unreachable(String)
        case unknown(String)
    }

    private static func describe(operation: String, path: String, detail: String) -> String {
        "\(operation) failed for \(path): \(detail)"
    }

    private static func category(of error: any Error, operation: String, path: String) -> Category {
        switch error {
        case let remote as RemoteError:
            return .remote(remote)
        case is CancellationError:
            return .remote(.cancelled)

        // Host identity
        case let mismatch as HostKeyMismatchError:
            return .remote(.hostKeyMismatch(expected: mismatch.expected.fingerprintSHA256, actual: mismatch.actual.sha256))
        case is InvalidHostKey:
            return .remote(.hostKeyMismatch(expected: "", actual: ""))

        // Credentials
        case let build as SSHAuthBuildError:
            return .remote(.authenticationFailed(build.errorDescription ?? "Invalid credentials"))
        case let keychain as KeychainError:
            if keychain == .itemNotFound {
                return .remote(.authenticationFailed("No saved password or key for this connection"))
            }
            return .unknown("Keychain error: \(keychain)")
        case let client as SSHClientError:
            switch client {
            case .allAuthenticationOptionsFailed:
                return .remote(.authenticationFailed("The server rejected the password or key"))
            case .unsupportedPasswordAuthentication:
                return .remote(.authenticationFailed("The server doesn't accept password sign-in"))
            case .unsupportedPrivateKeyAuthentication:
                return .remote(.authenticationFailed("The server doesn't accept key sign-in"))
            case .unsupportedHostBasedAuthentication:
                return .remote(.authenticationFailed("The server doesn't accept host-based sign-in"))
            case .channelCreationFailed:
                return .transport("the server refused to open a channel")
            }
        case is AuthenticationFailed:
            return .remote(.authenticationFailed("The server rejected the password or key"))
        case let citadel as CitadelError:
            if case .unauthorized = citadel {
                return .remote(.authenticationFailed("The server rejected the password or key"))
            }
            return .transport("SSH transport error (\(citadel))")

        // SFTP
        case let status as SFTPMessage.Status:
            return .remote(remoteError(forStatus: status.errorCode, message: status.message, operation: operation, path: path))
        case let sftp as Citadel.SFTPError:
            switch sftp {
            case .errorStatus(let status):
                return .remote(remoteError(forStatus: status.errorCode, message: status.message, operation: operation, path: path))
            case .connectionClosed:
                return .transport("the SFTP channel closed")
            case .missingResponse:
                return .timeout
            case .noResponseTarget, .unknownMessage, .invalidPayload:
                return .transport("SFTP protocol error (\(sftp))")
            case .invalidResponse, .fileHandleInvalid:
                return .unknown(describe(operation: operation, path: path, detail: "unexpected SFTP response (\(sftp))"))
            case .unsupportedVersion(let version):
                return .unknown("The server speaks SFTP version \(version.rawValue); only version 3 is supported")
            }

        // NIO
        case let channel as ChannelError:
            switch channel {
            case .connectTimeout:
                return .unreachable("timed out connecting")
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed:
                return .transport("the connection closed (\(channel))")
            case .writeHostUnreachable:
                return .unreachable("host unreachable")
            default:
                return .unknown("Network error: \(channel)")
            }
        case let io as IOError:
            return category(errno: io.errnoCode, description: "\(io)")
        case let connection as NIOConnectionError:
            if let dns = connection.dnsAError ?? connection.dnsAAAAError {
                return .unreachable("couldn't resolve \(connection.host) (\(dns))")
            }
            if let first = connection.connectionErrors.first {
                if case .unreachable(let message) = category(of: first.error, operation: operation, path: path) {
                    return .unreachable(message)
                }
                return .unreachable("couldn't connect to \(connection.host):\(connection.port) (\(first.error))")
            }
            return .unreachable("couldn't connect to \(connection.host):\(connection.port)")
        case let address as SocketAddressError:
            return .unreachable("couldn't resolve the host name (\(address))")
        case let ssh as NIOSSHError:
            if ssh.type == .invalidUserAuthSignature {
                return .remote(.authenticationFailed("The server rejected the key signature"))
            }
            return .transport("SSH protocol error (\(ssh))")

        // Foundation
        case let posix as POSIXError:
            return category(errno: posix.code.rawValue, description: posix.localizedDescription)
        case let cocoa as CocoaError:
            return .unknown("Local file error: \(cocoa.localizedDescription)")
        default:
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain {
                return category(errno: Int32(truncatingIfNeeded: ns.code), description: ns.localizedDescription)
            }
            return .unknown("\(operation) failed for \(path): \(String(describing: error))")
        }
    }

    private static func category(errno code: Int32, description: String) -> Category {
        switch code {
        case ECONNREFUSED: return .unreachable("connection refused")
        case EHOSTUNREACH, EHOSTDOWN: return .unreachable("host unreachable")
        case ENETUNREACH, ENETDOWN: return .unreachable("network unreachable")
        case EADDRNOTAVAIL: return .unreachable("address not available")
        case ECONNRESET: return .transport("connection reset by peer")
        case EPIPE: return .transport("broken pipe")
        case ENOTCONN, ESHUTDOWN: return .transport("socket not connected")
        case ECONNABORTED: return .transport("connection aborted")
        case ETIMEDOUT: return .transport("connection timed out")
        default: return .unknown("I/O error: \(description)")
        }
    }
}
