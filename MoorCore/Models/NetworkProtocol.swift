import Foundation

public enum NetworkProtocol: String, Hashable, Codable, CaseIterable, Sendable {
    case sftp
    case ftp
    case ftps

    public var defaultPort: Int {
        switch self {
        case .sftp: return 22
        case .ftp: return 21
        case .ftps: return 990
        }
    }

    public var displayName: String {
        switch self {
        case .sftp: return "SFTP"
        case .ftp: return "FTP"
        case .ftps: return "FTPS"
        }
    }
}
