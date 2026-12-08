import Foundation

public struct ServerConnection: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var nickname: String
    public var networkProtocol: NetworkProtocol
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: AuthenticationMethod
    public var defaultRemotePath: String?
    /// Where the server appears in Finder. Defaults to a subfolder of the
    /// shared "Moor" location.
    public var finderPresentation: FinderPresentation

    public init(
        id: UUID = UUID(),
        nickname: String,
        networkProtocol: NetworkProtocol,
        host: String,
        port: Int? = nil,
        username: String,
        authentication: AuthenticationMethod,
        defaultRemotePath: String? = nil,
        finderPresentation: FinderPresentation = .umbrella
    ) {
        self.id = id
        self.nickname = nickname
        self.networkProtocol = networkProtocol
        self.host = host
        self.port = port ?? networkProtocol.defaultPort
        self.username = username
        self.authentication = authentication
        self.defaultRemotePath = defaultRemotePath
        self.finderPresentation = finderPresentation
    }
}

/// How a server is shown in Finder.
public enum FinderPresentation: String, Codable, Sendable, Hashable, CaseIterable {
    /// A folder inside the single "Moor" location (the default).
    case umbrella
    /// Its own location in Finder's sidebar.
    case ownLocation
}

extension ServerConnection {
    private enum CodingKeys: String, CodingKey {
        case id, nickname, networkProtocol, host, port, username, authentication, defaultRemotePath, finderPresentation
    }

    // Hand-written so records saved before `finderPresentation` existed
    // still decode (as `.umbrella`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        nickname = try c.decode(String.self, forKey: .nickname)
        networkProtocol = try c.decode(NetworkProtocol.self, forKey: .networkProtocol)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        authentication = try c.decode(AuthenticationMethod.self, forKey: .authentication)
        defaultRemotePath = try c.decodeIfPresent(String.self, forKey: .defaultRemotePath)
        finderPresentation = try c.decodeIfPresent(FinderPresentation.self, forKey: .finderPresentation) ?? .umbrella
    }
}

public enum AuthenticationMethod: Hashable, Codable, Sendable {
    case password(keychainReference: String)
    case privateKey(path: URL, passphraseKeychainReference: String?)
}
