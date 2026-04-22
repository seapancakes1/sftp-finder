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

    public init(
        id: UUID = UUID(),
        nickname: String,
        networkProtocol: NetworkProtocol,
        host: String,
        port: Int? = nil,
        username: String,
        authentication: AuthenticationMethod,
        defaultRemotePath: String? = nil
    ) {
        self.id = id
        self.nickname = nickname
        self.networkProtocol = networkProtocol
        self.host = host
        self.port = port ?? networkProtocol.defaultPort
        self.username = username
        self.authentication = authentication
        self.defaultRemotePath = defaultRemotePath
    }
}

public enum AuthenticationMethod: Hashable, Codable, Sendable {
    case password(keychainReference: String)
    case privateKey(path: URL, passphraseKeychainReference: String?)
}
