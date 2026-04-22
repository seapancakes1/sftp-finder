import Foundation
import FileProvider

/// Translates MoorCore/Citadel errors into `NSFileProviderError` codes so Finder
/// surfaces human-understandable failure states (permission denied, host
/// unreachable, etc.) rather than opaque stack traces.
public enum FileProviderErrorMapper {
    public static func map(_ error: Error) -> NSError {
        if let nsError = error as NSError?, nsError.domain == NSFileProviderErrorDomain {
            return nsError
        }

        let description = String(describing: error).lowercased()
        if description.contains("authentication") || description.contains("unauthorized") || description.contains("password") || description.contains("permission denied") && description.contains("ssh") {
            return NSFileProviderError(.notAuthenticated) as NSError
        }
        if description.contains("permission") {
            return NSFileProviderError(.insufficientQuota) as NSError
        }
        if description.contains("no such file") || description.contains("nosuchfile") || description.contains("not found") {
            return NSFileProviderError(.noSuchItem) as NSError
        }
        if description.contains("timeout") || description.contains("timed out") || description.contains("unreachable") || description.contains("refused") || description.contains("network") || description.contains("host") && description.contains("down") {
            return NSFileProviderError(.serverUnreachable) as NSError
        }
        return NSFileProviderError(.cannotSynchronize) as NSError
    }
}

/// Humanizes errors from the SFTP/SSH layer for display in the main app's
/// Test Connection result and similar surfaces. Keeps messages short, plain,
/// and free of protocol jargon.
public enum HumanErrorFormatter {
    public static func describe(_ error: Error) -> String {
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
}
