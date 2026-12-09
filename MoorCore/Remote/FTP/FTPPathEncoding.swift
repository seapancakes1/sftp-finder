import Foundation

/// How Moor's absolute paths are written into FTP URLs and FTP commands.
///
/// FTP has no real notion of an absolute path that every server agrees on, so
/// `/` here means "the directory the server puts us in after login". That is
/// the server root for chrooted users (the common case) and the home
/// directory otherwise. URLs and quote commands both use that same base:
/// URLs are `ftp://host/<path>` (relative to login), and commands get the
/// path with its leading slash removed so they resolve against the login
/// directory too. `QUOTE` commands run before libcurl changes directory, so
/// this stays consistent.
enum FTPPathEncoding {
    /// Characters left unescaped in a URL path segment: RFC 3986 unreserved.
    private static let segmentAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    /// Percent-encodes each segment of a normalized absolute path. `/` stays a
    /// separator; `#`, `%`, `?`, spaces and non-ASCII are escaped. libcurl
    /// decodes the escapes before sending CWD/RETR/STOR.
    static func urlPath(_ path: String, directory: Bool = false) -> String {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        let encoded = segments.map { seg in
            String(seg).addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? String(seg)
        }
        var result = "/" + encoded.joined(separator: "/")
        if directory && !result.hasSuffix("/") { result += "/" }
        return result
    }

    /// Full URL for a path on a server.
    static func url(scheme: String, host: String, path: String, directory: Bool = false) -> String {
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(bracketed)\(urlPath(path, directory: directory))"
    }

    /// A path as an argument to an FTP command (MKD, DELE, RNFR, ...):
    /// relative to the login directory, no leading slash. Root becomes ".".
    static func commandArgument(_ path: String) -> String {
        let trimmed = path.drop(while: { $0 == "/" })
        return trimmed.isEmpty ? "." : String(trimmed)
    }

    /// FTP commands are one line. A path with CR, LF or NUL cannot be sent
    /// (and could smuggle a second command), so callers must reject it.
    static func isSendable(_ path: String) -> Bool {
        !path.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }
}
