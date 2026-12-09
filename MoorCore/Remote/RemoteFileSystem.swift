import Foundation

// MARK: - Contract for v2 remote access
//
// `RemoteFileSystem` is the only way the sync engine (and, from R3, the app)
// talks to a server. It replaces `RemoteFileClient`. Implementations must
// honour every rule in the doc comments; the sync engine's correctness
// depends on them:
//
// 1. All paths are absolute POSIX paths, normalized with `RemotePath.normalize`.
// 2. Every failure is thrown as `RemoteError`. Never leak library errors.
// 3. No operation may hang. Metadata operations have a deadline. Transfers
//    have an idle deadline (no bytes moved for N seconds), never a total one.
// 4. Cancelling the calling Task aborts the operation promptly and throws
//    `RemoteError.cancelled`.
// 5. `upload` is atomic from the server's point of view. Other clients see
//    either the old file or the complete new file, never a partial one.
// 6. Implementations must be safe to call concurrently from many Tasks.
//    They may serialize internally.

/// What kind of object a remote path names. Symlinks are resolved to their
/// target's kind when the target can be stat'ed; a dangling link reports
/// `.symlink`.
public enum RemoteItemKind: Int, Sendable, Codable, Hashable {
    case file = 0
    case directory = 1
    case symlink = 2
    case other = 3
}

/// Attributes of one remote file system object.
public struct RemoteItem: Hashable, Sendable, Codable {
    /// Absolute, normalized path.
    public let path: String
    /// Last path component.
    public let name: String
    public let kind: RemoteItemKind
    /// Bytes for files; 0 for directories when the server doesn't report it.
    public let size: Int64
    /// Server modification time at whole-second precision (SFTP v3 granularity).
    public let modifiedAt: Date?
    /// Permission bits only (`mode & 0o7777`), when the server reports them.
    public let permissions: UInt16?

    public init(path: String, name: String, kind: RemoteItemKind, size: Int64, modifiedAt: Date?, permissions: UInt16?) {
        self.path = path
        self.name = name
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
    }

    public var isDirectory: Bool { kind == .directory }
}

/// Progress callback for transfers: total bytes moved so far.
public typealias TransferProgress = @Sendable (Int64) -> Void

public protocol RemoteFileSystem: Sendable {
    /// Children of a directory, excluding `.` and `..`. Order is unspecified.
    /// Throws `.notFound` if the directory doesn't exist and `.wrongKind` if
    /// the path is not a directory.
    func list(_ path: String) async throws -> [RemoteItem]

    /// Attributes of one path, following symlinks. Throws `.notFound`.
    func stat(_ path: String) async throws -> RemoteItem

    /// Streams a remote file into `localURL`, which is created or truncated.
    /// Never buffers the whole file in memory. Calls `progress` as bytes
    /// arrive. Returns the attributes the server reported when the transfer
    /// started.
    @discardableResult
    func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem

    /// Atomically creates or replaces the file at `path` with the contents
    /// of `localURL`:
    /// 1. Stream the bytes to a temporary sibling named per
    ///    `RemoteTempNaming.temporaryName(for:)`.
    /// 2. Rename it over `path`. If the server refuses to rename over an
    ///    existing file, remove the target and rename again.
    /// The temporary file is removed on any failure, including cancellation.
    /// Returns the final attributes of `path`, stat'ed after the rename.
    /// Throws `.notFound` if the parent directory doesn't exist.
    @discardableResult
    func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem

    /// Creates one directory; the parent must exist. Throws `.alreadyExists`
    /// if anything already exists at `path`. Returns the new attributes.
    @discardableResult
    func createDirectory(_ path: String) async throws -> RemoteItem

    /// Removes a file or symlink. Throws `.notFound`, or `.wrongKind` if the
    /// path is a directory.
    func removeFile(_ path: String) async throws

    /// Removes an empty directory. Throws `.notEmpty`, `.notFound`, or
    /// `.wrongKind` if the path is not a directory.
    func removeDirectory(_ path: String) async throws

    /// Removes a file, or a directory with everything below it, depth-first.
    /// Succeeds if `path` doesn't exist.
    func removeRecursively(_ path: String) async throws

    /// Renames or moves within the same server. Never overwrites: throws
    /// `.alreadyExists` if `newPath` exists, and `.notFound` if `oldPath`
    /// doesn't.
    func rename(_ oldPath: String, to newPath: String) async throws
}

/// Naming for upload temporaries. Shared by implementations, which create
/// them, and the sync engine, which must hide them from Finder listings.
public enum RemoteTempNaming {
    public static let marker = ".moor-upload-"

    /// `.<name>.moor-upload-<8 hex chars>`. The leading dot keeps the file
    /// hidden in most server-side tools as well.
    public static func temporaryName(for name: String) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return ".\(name)\(marker)\(token)"
    }

    public static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(".") && name.contains(marker)
    }

    /// The name a temporary was made for: `a.txt` for
    /// `.a.txt.moor-upload-1a2b3c4d`; nil for other names.
    public static func targetName(of name: String) -> String? {
        guard isTemporary(name), let range = name.range(of: marker, options: .backwards) else { return nil }
        let token = name[range.upperBound...]
        guard token.count == 8, token.allSatisfy(\.isHexDigit) else { return nil }
        let target = name[name.index(after: name.startIndex)..<range.lowerBound]
        return target.isEmpty ? nil : String(target)
    }
}
