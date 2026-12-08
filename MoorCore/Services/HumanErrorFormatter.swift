import Foundation
import CLibcurl

/// Humanizes errors from the SFTP/SSH layer for display in the main app's
/// Test Connection result and similar surfaces. Keeps messages short, plain,
/// and free of protocol jargon.
public enum HumanErrorFormatter {
    public static func describe(_ error: Error) -> String {
        // Curl errors: prefer numeric-code-based mapping over message parsing.
        if let ftp = error as? FTPError, case .curl(let code, let msg) = ftp {
            return describeCurlCode(code, fallback: msg)
        }
        if let localized = error as? LocalizedError, let message = localized.errorDescription {
            return message
        }
        let raw = String(describing: error).lowercased()
        if raw.contains("authentication") || raw.contains("auth-fail") || raw.contains("permission denied") && raw.contains("publickey") {
            return "Server rejected your credentials. Check your username, password, or key passphrase."
        }
        if raw.contains("wrong passphrase") {
            return "The passphrase didn't decrypt the private key."
        }
        if raw.contains("host key") || raw.contains("hostkey") {
            return "The server's host key couldn't be verified."
        }
        if raw.contains("timeout") || raw.contains("timed out") {
            return "The server took too long to respond."
        }
        if raw.contains("connection refused") || raw.contains("refused") {
            return "The server refused the connection. Check the host and port."
        }
        if raw.contains("unreachable") || raw.contains("no route") {
            return "Couldn't reach the server. Check the host and your network."
        }
        if raw.contains("nxdomain") || raw.contains("name not resolved") || raw.contains("no such host") {
            return "That hostname doesn't resolve. Check for typos."
        }
        if raw.contains("ssl") || raw.contains("tls") {
            return "Secure channel negotiation failed."
        }
        return error.localizedDescription
    }

    private static func describeCurlCode(_ code: Int32, fallback: String) -> String {
        switch UInt32(code) {
        case CURLE_LOGIN_DENIED.rawValue:
            return "The server rejected your username or password."
        case CURLE_COULDNT_RESOLVE_HOST.rawValue:
            return "That hostname doesn't resolve. Check for typos."
        case CURLE_COULDNT_CONNECT.rawValue:
            return "Couldn't connect. Check the host and port."
        case CURLE_OPERATION_TIMEDOUT.rawValue:
            return "The server took too long to respond."
        case CURLE_SSL_CONNECT_ERROR.rawValue, CURLE_SSL_CIPHER.rawValue:
            return "Secure channel negotiation failed."
        case CURLE_PEER_FAILED_VERIFICATION.rawValue, CURLE_SSL_CERTPROBLEM.rawValue, CURLE_SSL_CACERT_BADFILE.rawValue:
            return "The server's TLS certificate couldn't be verified."
        case CURLE_REMOTE_FILE_NOT_FOUND.rawValue:
            return "That file or folder doesn't exist on the server."
        case CURLE_REMOTE_ACCESS_DENIED.rawValue:
            return "The server denied access to that path."
        default:
            return fallback
        }
    }
}
