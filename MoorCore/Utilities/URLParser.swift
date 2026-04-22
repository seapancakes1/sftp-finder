import Foundation

public struct ParsedConnectionURL: Equatable, Sendable {
    public var networkProtocol: NetworkProtocol
    public var host: String
    public var port: Int
    public var username: String?
    public var path: String?
}

public enum ConnectionURLParser {
    /// Parses strings like `sftp://alice@example.com:2222/srv/www`. Accepts bare
    /// `user@host` (no scheme → SFTP, default port). Returns nil when no host can
    /// be extracted; the UI surfaces "Couldn't read that URL" for this case.
    public static func parse(_ raw: String) -> ParsedConnectionURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withScheme = trimmed.contains("://") ? trimmed : "sftp://\(trimmed)"
        guard let components = URLComponents(string: withScheme) else { return nil }
        guard let host = components.host, !host.isEmpty else { return nil }

        let networkProtocol: NetworkProtocol = {
            switch components.scheme?.lowercased() {
            case "ftp": return .ftp
            case "ftps": return .ftps
            case "sftp", "ssh", nil: return .sftp
            default: return .sftp
            }
        }()

        return ParsedConnectionURL(
            networkProtocol: networkProtocol,
            host: host,
            port: components.port ?? networkProtocol.defaultPort,
            username: components.user?.removingPercentEncoding,
            path: {
                let p = components.path
                return p.isEmpty ? nil : p
            }()
        )
    }
}
