import Foundation

/// A failed libcurl transfer, before translation to `RemoteError`. Internal:
/// never escapes `FTPFileSystem`.
struct CurlFailure: Error, Equatable {
    /// `CURLcode` raw value.
    var code: Int32
    /// Last FTP reply code libcurl saw (CURLINFO_RESPONSE_CODE), 0 if none.
    var responseCode: Int
    /// libcurl's error buffer text, or `curl_easy_strerror`.
    var message: String
    /// True once the control connection was established.
    var connected: Bool
    /// Set when the local file (not the server) failed, e.g. disk full.
    var localError: String? = nil
    var localOutOfSpace: Bool = false
}

/// `CURLcode` values used for classification. Named so the table below reads
/// like the libcurl docs; values are ABI-stable.
enum CurlCode {
    static let unsupportedProtocol: Int32 = 1
    static let couldntResolveProxy: Int32 = 5
    static let couldntResolveHost: Int32 = 6
    static let couldntConnect: Int32 = 7
    static let weirdServerReply: Int32 = 8
    static let remoteAccessDenied: Int32 = 9      // also: CWD failed
    static let acceptTimeout: Int32 = 12
    static let weirdPASVReply: Int32 = 13
    static let weird227Format: Int32 = 14
    static let cantGetHost: Int32 = 15
    static let couldntSetType: Int32 = 17
    static let partialFile: Int32 = 18
    static let couldntRetrieve: Int32 = 19
    static let quoteError: Int32 = 21
    static let writeError: Int32 = 23
    static let uploadFailed: Int32 = 25
    static let readError: Int32 = 26
    static let operationTimedOut: Int32 = 28
    static let sslConnectError: Int32 = 35
    static let abortedByCallback: Int32 = 42
    static let gotNothing: Int32 = 52
    static let sendError: Int32 = 55
    static let recvError: Int32 = 56
    static let sslCertProblem: Int32 = 58
    static let sslCipher: Int32 = 59
    static let peerFailedVerification: Int32 = 60
    static let useSSLFailed: Int32 = 64
    static let loginDenied: Int32 = 67
    static let sslCACertBadFile: Int32 = 77
    static let remoteFileNotFound: Int32 = 78
    static let sslShutdownFailed: Int32 = 80
    static let sslIssuerError: Int32 = 83
    static let sslPinnedKey: Int32 = 90
    static let sslInvalidCertStatus: Int32 = 91

    static let tlsFailures: Set<Int32> = [
        sslConnectError, sslCertProblem, sslCipher, peerFailedVerification, useSSLFailed,
        sslCACertBadFile, sslShutdownFailed, sslIssuerError, sslPinnedKey, sslInvalidCertStatus,
    ]

    /// Codes where libcurl's FTP state machine reports a rejected command and
    /// `responseCode` holds that command's reply.
    static let replyErrors: Set<Int32> = [
        remoteAccessDenied, couldntSetType, couldntRetrieve, quoteError, uploadFailed,
        loginDenied, remoteFileNotFound,
    ]
}

/// Translates `CurlFailure` into `RemoteError`.
///
/// 550 is the FTP "nope" reply for missing paths, permission problems and
/// wrong kinds alike. This type only applies the default for the caller's
/// `Intent`; operations that need precision (mkdir, rmdir, rename) look at
/// `responseCode` first and follow up with a stat or list.
enum FTPErrorClassifier {
    enum Intent {
        /// Reading something that should exist: 550 means not found.
        case read
        /// Creating or changing something: 550/553 means refused.
        case write
    }

    /// Reply codes that mean "this server doesn't implement that command".
    static func isUnsupportedCommand(_ failure: CurlFailure) -> Bool {
        [500, 501, 502, 504].contains(failure.responseCode)
            && CurlCode.replyErrors.contains(failure.code)
    }

    static func classify(_ failure: CurlFailure, path: String, intent: Intent, operation: String) -> RemoteError {
        let code = failure.code

        if code == CurlCode.abortedByCallback { return .cancelled }

        if let local = failure.localError {
            return failure.localOutOfSpace ? .noSpace(path: path) : .other("Local file error: \(local)")
        }

        switch code {
        case CurlCode.couldntResolveHost, CurlCode.couldntResolveProxy:
            return .unreachable(failure.message)
        case CurlCode.couldntConnect:
            // After the control connection is up this is the passive data
            // connection failing, which is a dropped session, not an
            // unreachable server.
            return failure.connected
                ? .connectionLost("Could not open a data connection: \(failure.message)")
                : .unreachable(failure.message)
        case CurlCode.loginDenied:
            return .authenticationFailed(failure.message)
        case CurlCode.operationTimedOut:
            return failure.connected
                ? .timedOut(operation: operation)
                : .unreachable("Connection timed out")
        case CurlCode.acceptTimeout:
            return .timedOut(operation: operation)
        case CurlCode.sendError, CurlCode.recvError, CurlCode.gotNothing, CurlCode.partialFile,
             CurlCode.weirdServerReply:
            return .connectionLost(failure.message)
        case CurlCode.weirdPASVReply, CurlCode.weird227Format, CurlCode.cantGetHost:
            return .other("The server's passive mode reply could not be used: \(failure.message)")
        case CurlCode.remoteFileNotFound:
            return .notFound(path: path)
        default:
            break
        }

        if CurlCode.tlsFailures.contains(code) {
            return .other("Secure connection failed: \(failure.message)")
        }

        if CurlCode.replyErrors.contains(code) {
            switch failure.responseCode {
            case 530, 532:
                return .authenticationFailed(failure.message)
            case 421:
                return .connectionLost("Server closed the connection (421)")
            case 552, 452:
                return .noSpace(path: path)
            case 550, 553:
                // Failing CWD (code 9) means the directory we addressed is
                // missing or inaccessible: treat as not found.
                if code == CurlCode.remoteAccessDenied { return .notFound(path: path) }
                return intent == .read ? .notFound(path: path) : .permissionDenied(path: path)
            case 450, 451:
                return .other("Server could not complete the request (\(failure.responseCode)): \(failure.message)")
            default:
                return .other("FTP error \(failure.responseCode): \(failure.message)")
            }
        }

        return .other("FTP error (\(code)): \(failure.message)")
    }
}
