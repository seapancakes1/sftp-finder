import Foundation
import CLibcurl

/// Errors surfaced from the libcurl-backed FTP/FTPS client.
///
/// `curl(code:message:)` carries the raw numeric `CURLcode` plus a human-
/// readable string from `curl_easy_strerror`. The numeric code is what
/// `FileProviderErrorMapper` / `HumanErrorFormatter` switch on — messages
/// change between libcurl versions, integers don't.
public enum FTPError: LocalizedError, Equatable {
    case notConnected
    case curl(code: Int32, message: String)
    case badListing
    case unsupportedAuth

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to the server."
        case .curl(_, let message): return message
        case .badListing: return "The server returned a directory listing we couldn't parse."
        case .unsupportedAuth: return "FTP and FTPS only support password authentication."
        }
    }

    /// Transient curl error codes — these correspond to network-level failures
    /// where a retry or reconnect is likely to succeed. The FileProvider pool
    /// uses this (via `Retry.isTransient`) to decide whether to evict a stale
    /// pooled client and try again.
    public var isTransientCurlError: Bool {
        guard case .curl(let code, _) = self else { return false }
        switch Int(code) {
        case Int(CURLE_COULDNT_CONNECT.rawValue),
             Int(CURLE_OPERATION_TIMEDOUT.rawValue),
             Int(CURLE_SEND_ERROR.rawValue),
             Int(CURLE_RECV_ERROR.rawValue),
             Int(CURLE_GOT_NOTHING.rawValue),
             Int(CURLE_PARTIAL_FILE.rawValue):
            return true
        default:
            return false
        }
    }
}
