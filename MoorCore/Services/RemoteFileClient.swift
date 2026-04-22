import Foundation

public struct RemoteFile: Hashable, Sendable {
    public let path: String
    public let name: String
    public let size: Int64
    public let modifiedAt: Date?
    public let isDirectory: Bool
    public let permissions: UInt16?

    public init(path: String, name: String, size: Int64, modifiedAt: Date?, isDirectory: Bool, permissions: UInt16?) {
        self.path = path
        self.name = name
        self.size = size
        self.modifiedAt = modifiedAt
        self.isDirectory = isDirectory
        self.permissions = permissions
    }
}

public protocol RemoteFileClient: Sendable {
    func connect() async throws
    func disconnect() async

    func listDirectory(at path: String) async throws -> [RemoteFile]
    func downloadFile(at remotePath: String, to localURL: URL) async throws
    func uploadFile(at localURL: URL, to remotePath: String) async throws
    func createDirectory(at path: String) async throws
    func remove(at path: String) async throws
    func rename(from oldPath: String, to newPath: String) async throws
}
