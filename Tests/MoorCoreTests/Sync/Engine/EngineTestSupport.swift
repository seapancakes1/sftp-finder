import Foundation
@testable import MoorCore

/// Minimal in-memory server for engine tests. Paths are absolute; "/" exists.
/// Every write gets a strictly increasing whole-second mtime, so content
/// versions differ between writes the way they would on a real server.
final class FakeRemoteFS: RemoteFileSystem, @unchecked Sendable {
    struct Node {
        var isDirectory: Bool
        var data: Data
        var mtime: Date
        var permissions: UInt16
    }

    /// `readOnly` refuses writes (upload, mkdir, rename, remove) with
    /// `permissionDenied` but still allows listing and downloads.
    enum Mode { case online, offline, authFailure, readOnly }

    private let lock = NSLock()
    private var nodes: [String: Node]
    private var tick: TimeInterval = 1_700_000_000
    private var _mode: Mode = .online
    private var _calls: [String] = []
    private var _beforeList: (@Sendable (String) async -> Void)?
    private var _failList: [String: RemoteError] = [:]
    private var _afterListSnapshot: (@Sendable (String) async -> Void)?

    init() {
        nodes = ["/": Node(isDirectory: true, data: Data(), mtime: Date(timeIntervalSince1970: 1_700_000_000), permissions: 0o755)]
    }

    // MARK: Test controls

    var mode: Mode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }

    var calls: [String] { lock.withLock { _calls } }

    /// Listings of these paths fail with the given error.
    var failList: [String: RemoteError] {
        get { lock.withLock { _failList } }
        set { lock.withLock { _failList = newValue } }
    }

    /// Runs before a listing is taken, e.g. to make a change the listing
    /// should already see.
    var beforeList: (@Sendable (String) async -> Void)? {
        get { lock.withLock { _beforeList } }
        set { lock.withLock { _beforeList = newValue } }
    }

    /// Runs after a listing is taken but before it's returned, e.g. to make
    /// a change the listing can't contain.
    var afterListSnapshot: (@Sendable (String) async -> Void)? {
        get { lock.withLock { _afterListSnapshot } }
        set { lock.withLock { _afterListSnapshot = newValue } }
    }

    func resetCalls() { lock.withLock { _calls.removeAll() } }

    func mkdir(_ path: String) {
        lock.withLock {
            nodes[path] = Node(isDirectory: true, data: Data(), mtime: nextTime(), permissions: 0o755)
        }
    }

    func write(_ path: String, _ text: String) {
        lock.withLock {
            nodes[path] = Node(isDirectory: false, data: Data(text.utf8), mtime: nextTime(), permissions: 0o644)
        }
    }

    /// A write with a chosen modification time (e.g. a file left long ago).
    func write(_ path: String, _ text: String, modifiedAt: Date) {
        lock.withLock {
            nodes[path] = Node(isDirectory: false, data: Data(text.utf8), mtime: modifiedAt, permissions: 0o644)
        }
    }

    func delete(_ path: String) {
        lock.withLock { removeSubtree(path) }
    }

    func text(_ path: String) -> String? {
        lock.withLock { nodes[path].flatMap { $0.isDirectory ? nil : String(decoding: $0.data, as: UTF8.self) } }
    }

    func exists(_ path: String) -> Bool { lock.withLock { nodes[path] != nil } }

    func childNames(_ path: String) -> [String] {
        lock.withLock { children(of: path).map { RemotePath.filename(of: $0) }.sorted() }
    }

    // MARK: Helpers (lock held)

    private func nextTime() -> Date {
        tick += 1
        return Date(timeIntervalSince1970: tick)
    }

    private func children(of path: String) -> [String] {
        nodes.keys.filter { $0 != "/" && RemotePath.parent(of: $0) == path }
    }

    private func removeSubtree(_ path: String) {
        let prefix = path == "/" ? "/" : path + "/"
        for key in nodes.keys where key == path || key.hasPrefix(prefix) {
            nodes.removeValue(forKey: key)
        }
    }

    private func item(_ path: String, _ node: Node) -> RemoteItem {
        RemoteItem(path: path, name: RemotePath.filename(of: path),
                   kind: node.isDirectory ? .directory : .file,
                   size: node.isDirectory ? 0 : Int64(node.data.count),
                   modifiedAt: node.mtime, permissions: node.permissions)
    }

    private func gate(_ op: String, _ path: String) throws {
        _calls.append("\(op) \(path)")
        switch _mode {
        case .online: return
        case .offline: throw RemoteError.unreachable("fake offline")
        case .authFailure: throw RemoteError.authenticationFailed("fake auth")
        case .readOnly:
            if ["list", "stat", "download"].contains(op) { return }
            throw RemoteError.permissionDenied(path: path)
        }
    }

    private func requireParentDirectory(_ path: String) throws {
        guard let parent = nodes[RemotePath.parent(of: path)], parent.isDirectory else {
            throw RemoteError.notFound(path: RemotePath.parent(of: path))
        }
    }

    // MARK: RemoteFileSystem

    func list(_ path: String) async throws -> [RemoteItem] {
        if let hook = beforeList { await hook(path) }
        let listing = try lock.withLock {
            try gate("list", path)
            if let failure = _failList[path] { throw failure }
            guard let node = nodes[path] else { throw RemoteError.notFound(path: path) }
            guard node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            return children(of: path).compactMap { child in nodes[child].map { item(child, $0) } }
        }
        if let hook = afterListSnapshot { await hook(path) }
        return listing
    }

    func stat(_ path: String) async throws -> RemoteItem {
        try lock.withLock {
            try gate("stat", path)
            guard let node = nodes[path] else { throw RemoteError.notFound(path: path) }
            return item(path, node)
        }
    }

    func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        let (data, result): (Data, RemoteItem) = try lock.withLock {
            try gate("download", path)
            guard let node = nodes[path] else { throw RemoteError.notFound(path: path) }
            guard !node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            return (node.data, item(path, node))
        }
        try data.write(to: localURL)
        progress?(Int64(data.count))
        return result
    }

    func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        let data = try Data(contentsOf: localURL)
        return try lock.withLock {
            try gate("upload", path)
            try requireParentDirectory(path)
            if let existing = nodes[path], existing.isDirectory { throw RemoteError.wrongKind(path: path) }
            let node = Node(isDirectory: false, data: data, mtime: nextTime(), permissions: 0o644)
            nodes[path] = node
            return item(path, node)
        }
    }

    func createDirectory(_ path: String) async throws -> RemoteItem {
        try lock.withLock {
            try gate("mkdir", path)
            if nodes[path] != nil { throw RemoteError.alreadyExists(path: path) }
            try requireParentDirectory(path)
            let node = Node(isDirectory: true, data: Data(), mtime: nextTime(), permissions: 0o755)
            nodes[path] = node
            return item(path, node)
        }
    }

    func removeFile(_ path: String) async throws {
        try lock.withLock {
            try gate("rm", path)
            guard let node = nodes[path] else { throw RemoteError.notFound(path: path) }
            guard !node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            nodes.removeValue(forKey: path)
        }
    }

    func removeDirectory(_ path: String) async throws {
        try lock.withLock {
            try gate("rmdir", path)
            guard let node = nodes[path] else { throw RemoteError.notFound(path: path) }
            guard node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            guard children(of: path).isEmpty else { throw RemoteError.notEmpty(path: path) }
            nodes.removeValue(forKey: path)
        }
    }

    func removeRecursively(_ path: String) async throws {
        try lock.withLock {
            try gate("rm -r", path)
            guard nodes[path] != nil else { throw RemoteError.notFound(path: path) }
            removeSubtree(path)
        }
    }

    func rename(_ oldPath: String, to newPath: String) async throws {
        try lock.withLock {
            try gate("rename", "\(oldPath) -> \(newPath)")
            guard nodes[oldPath] != nil else { throw RemoteError.notFound(path: oldPath) }
            guard nodes[newPath] == nil else { throw RemoteError.alreadyExists(path: newPath) }
            try requireParentDirectory(newPath)
            let prefix = oldPath + "/"
            for key in nodes.keys where key == oldPath || key.hasPrefix(prefix) {
                guard let node = nodes.removeValue(forKey: key) else { continue }
                nodes[newPath + key.dropFirst(oldPath.count)] = node
            }
        }
    }
}

/// Records signals instead of talking to File Provider.
final class RecordingSignaler: SyncSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private var _workingSet = 0
    private var _resolved = 0

    var workingSetSignals: Int { lock.withLock { _workingSet } }
    var errorResolvedSignals: Int { lock.withLock { _resolved } }

    func signalWorkingSet() async { lock.withLock { _workingSet += 1 } }
    func signalErrorsResolved() async { lock.withLock { _resolved += 1 } }
}

// `TestClock` (settable clock) lives in Remote/FakeRemoteSession.swift.

extension SyncServer {
    static func test(_ name: String, id: UUID = UUID(), root: String = "/") -> SyncServer {
        SyncServer(id: id, displayName: name, rootPath: root, settingsFingerprint: "v1")
    }
}
