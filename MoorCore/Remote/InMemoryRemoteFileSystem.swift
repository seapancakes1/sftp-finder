import Foundation
import os

/// A thread-safe, in-memory `RemoteFileSystem` with the contract's error
/// semantics, for tests of code that sits on top of the remote layer.
///
/// - Paths are normalized with `RemotePath.normalize`. `/` always exists.
/// - Modification times come from the injected clock, truncated to whole
///   seconds like SFTP v3. Creating, removing or renaming an entry also
///   touches its parent directory's mtime, as POSIX servers do.
/// - Uploads are atomic: the new contents appear in one step.
/// - `server…` helpers change state as another client would, bypassing
///   faults, latency and call counters.
/// - Faults: `failNext(_:with:)` queues errors per operation;
///   `setOffline(true)` makes every operation throw `.connectionLost`;
///   `setLatency(_:for:)` delays operations (cancellable: a cancelled
///   caller gets `.cancelled`).
/// - Symlinks are not modelled.
public final class InMemoryRemoteFileSystem: RemoteFileSystem, Sendable {
    public enum Operation: String, Sendable, CaseIterable, Hashable {
        case list
        case stat
        case download
        case upload
        case createDirectory
        case removeFile
        case removeDirectory
        case removeRecursively
        case rename
    }

    private enum Node: Sendable {
        case file(Data, modifiedAt: Date, permissions: UInt16)
        case directory(modifiedAt: Date, permissions: UInt16)

        var isDirectory: Bool {
            if case .directory = self { return true }
            return false
        }
    }

    private struct State: Sendable {
        var nodes: [String: Node]
        var queuedFaults: [Operation: [RemoteError]] = [:]
        var offline = false
        var latency: [Operation: Duration] = [:]
        var defaultLatency: Duration?
        var calls: [Operation: Int] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    private let clock: @Sendable () -> Date

    /// - Parameter clock: Source of modification times. Truncated to whole seconds.
    public init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
        let root = Node.directory(modifiedAt: Self.truncate(clock()), permissions: 0o755)
        self.state = OSAllocatedUnfairLock(initialState: State(nodes: [RemotePath.rootPath: root]))
    }

    // MARK: - Fault injection

    /// The next call of `operation` throws `error` (queued; one per call).
    public func failNext(_ operation: Operation, with error: RemoteError) {
        state.withLock { $0.queuedFaults[operation, default: []].append(error) }
    }

    /// While offline every operation throws `.connectionLost`.
    public func setOffline(_ offline: Bool) {
        state.withLock { $0.offline = offline }
    }

    /// Delays `operation` (or, with nil, every operation without its own
    /// setting) by `latency` before it runs. Pass nil latency to clear.
    public func setLatency(_ latency: Duration?, for operation: Operation? = nil) {
        state.withLock { s in
            if let operation {
                s.latency[operation] = latency
            } else {
                s.defaultLatency = latency
            }
        }
    }

    public func callCount(_ operation: Operation) -> Int {
        state.withLock { $0.calls[operation, default: 0] }
    }

    public var totalCallCount: Int {
        state.withLock { $0.calls.values.reduce(0, +) }
    }

    public func resetCallCounts() {
        state.withLock { $0.calls.removeAll() }
    }

    // MARK: - Server-side mutation (bypasses faults and counters)

    /// Creates or replaces a file, creating missing parent directories.
    public func serverWrite(_ path: String, contents: Data, modifiedAt: Date? = nil) {
        let path = RemotePath.normalize(path)
        let time = Self.truncate(modifiedAt ?? clock())
        state.withLock { s in
            Self.makeDirectories(RemotePath.parent(of: path), in: &s, at: time)
            let permissions: UInt16
            if case .file(_, _, let existing)? = s.nodes[path] { permissions = existing } else { permissions = 0o644 }
            if s.nodes[path]?.isDirectory == true { Self.removeSubtree(path, in: &s) }
            s.nodes[path] = .file(contents, modifiedAt: time, permissions: permissions)
            Self.touchParent(of: path, in: &s, at: time)
        }
    }

    /// `mkdir -p`.
    public func serverMakeDirectory(_ path: String, modifiedAt: Date? = nil) {
        let time = Self.truncate(modifiedAt ?? clock())
        state.withLock { Self.makeDirectories(RemotePath.normalize(path), in: &$0, at: time) }
    }

    /// `rm -rf`; no error if missing.
    public func serverRemove(_ path: String) {
        let path = RemotePath.normalize(path)
        guard path != RemotePath.rootPath else { return }
        let time = Self.truncate(clock())
        state.withLock { s in
            guard s.nodes[path] != nil else { return }
            Self.removeSubtree(path, in: &s)
            Self.touchParent(of: path, in: &s, at: time)
        }
    }

    /// `mv -f`: moves a file or subtree, replacing whatever is at `newPath`
    /// and creating its missing parents. No-op if `oldPath` is missing.
    public func serverRename(_ oldPath: String, to newPath: String) {
        let old = RemotePath.normalize(oldPath)
        let new = RemotePath.normalize(newPath)
        guard old != new, old != RemotePath.rootPath, !Self.isAncestor(old, of: new) else { return }
        let time = Self.truncate(clock())
        state.withLock { s in
            guard s.nodes[old] != nil else { return }
            Self.makeDirectories(RemotePath.parent(of: new), in: &s, at: time)
            Self.removeSubtree(new, in: &s)
            Self.move(old, to: new, in: &s)
            Self.touchParent(of: old, in: &s, at: time)
            Self.touchParent(of: new, in: &s, at: time)
        }
    }

    /// Sets a file's or directory's modification time.
    public func serverSetModificationDate(_ date: Date, for path: String) {
        let path = RemotePath.normalize(path)
        let time = Self.truncate(date)
        state.withLock { s in
            switch s.nodes[path] {
            case .file(let data, _, let permissions)?: s.nodes[path] = .file(data, modifiedAt: time, permissions: permissions)
            case .directory(_, let permissions)?: s.nodes[path] = .directory(modifiedAt: time, permissions: permissions)
            case nil: break
            }
        }
    }

    public func contents(of path: String) -> Data? {
        let path = RemotePath.normalize(path)
        return state.withLock { s in
            if case .file(let data, _, _)? = s.nodes[path] { return data }
            return nil
        }
    }

    public func exists(_ path: String) -> Bool {
        let path = RemotePath.normalize(path)
        return state.withLock { $0.nodes[path] != nil }
    }

    /// Attributes without counting a call or applying faults.
    public func item(at path: String) -> RemoteItem? {
        let path = RemotePath.normalize(path)
        return state.withLock { s in s.nodes[path].map { Self.item(path, $0) } }
    }

    /// Every path below `/`, sorted. For assertions and debugging.
    public func allPaths() -> [String] {
        state.withLock { $0.nodes.keys.filter { $0 != RemotePath.rootPath }.sorted() }
    }

    // MARK: - RemoteFileSystem

    public func list(_ path: String) async throws -> [RemoteItem] {
        let path = RemotePath.normalize(path)
        try await enter(.list)
        return try state.withLock { s in
            guard let node = s.nodes[path] else { throw RemoteError.notFound(path: path) }
            guard node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            return Self.children(of: path, in: s).map { Self.item($0, s.nodes[$0] ?? node) }
        }
    }

    public func stat(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        try await enter(.stat)
        return try state.withLock { s in
            guard let node = s.nodes[path] else { throw RemoteError.notFound(path: path) }
            return Self.item(path, node)
        }
    }

    @discardableResult
    public func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        try await enter(.download)
        let (item, data) = try state.withLock { s -> (RemoteItem, Data) in
            guard let node = s.nodes[path] else { throw RemoteError.notFound(path: path) }
            guard case .file(let data, _, _) = node else { throw RemoteError.wrongKind(path: path) }
            return (Self.item(path, node), data)
        }
        do {
            try data.write(to: localURL)
        } catch {
            throw RemoteError.other("Couldn't write the local file \(localURL.path): \(error.localizedDescription)")
        }
        progress?(Int64(data.count))
        return item
    }

    @discardableResult
    public func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        try await enter(.upload)
        guard path != RemotePath.rootPath else { throw RemoteError.wrongKind(path: path) }
        let data: Data
        do {
            data = try Data(contentsOf: localURL)
        } catch {
            throw RemoteError.other("Couldn't read the local file \(localURL.path): \(error.localizedDescription)")
        }
        let time = Self.truncate(clock())
        let item = try state.withLock { s -> RemoteItem in
            let parent = RemotePath.parent(of: path)
            guard s.nodes[parent]?.isDirectory == true else { throw RemoteError.notFound(path: parent) }
            let permissions: UInt16
            switch s.nodes[path] {
            case .directory?: throw RemoteError.wrongKind(path: path)
            case .file(_, _, let existing)?: permissions = existing
            case nil: permissions = 0o644
            }
            let node = Node.file(data, modifiedAt: time, permissions: permissions)
            s.nodes[path] = node
            Self.touchParent(of: path, in: &s, at: time)
            return Self.item(path, node)
        }
        progress?(Int64(data.count))
        return item
    }

    @discardableResult
    public func createDirectory(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        try await enter(.createDirectory)
        let time = Self.truncate(clock())
        return try state.withLock { s in
            guard s.nodes[path] == nil else { throw RemoteError.alreadyExists(path: path) }
            let parent = RemotePath.parent(of: path)
            guard s.nodes[parent]?.isDirectory == true else { throw RemoteError.notFound(path: parent) }
            let node = Node.directory(modifiedAt: time, permissions: 0o755)
            s.nodes[path] = node
            Self.touchParent(of: path, in: &s, at: time)
            return Self.item(path, node)
        }
    }

    public func removeFile(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await enter(.removeFile)
        let time = Self.truncate(clock())
        try state.withLock { s in
            guard let node = s.nodes[path] else { throw RemoteError.notFound(path: path) }
            guard !node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            s.nodes[path] = nil
            Self.touchParent(of: path, in: &s, at: time)
        }
    }

    public func removeDirectory(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await enter(.removeDirectory)
        let time = Self.truncate(clock())
        try state.withLock { s in
            guard let node = s.nodes[path] else { throw RemoteError.notFound(path: path) }
            guard node.isDirectory else { throw RemoteError.wrongKind(path: path) }
            guard path != RemotePath.rootPath else { throw RemoteError.permissionDenied(path: path) }
            guard Self.children(of: path, in: s).isEmpty else { throw RemoteError.notEmpty(path: path) }
            s.nodes[path] = nil
            Self.touchParent(of: path, in: &s, at: time)
        }
    }

    public func removeRecursively(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await enter(.removeRecursively)
        guard path != RemotePath.rootPath else { throw RemoteError.permissionDenied(path: path) }
        let time = Self.truncate(clock())
        state.withLock { s in
            guard s.nodes[path] != nil else { return }
            Self.removeSubtree(path, in: &s)
            Self.touchParent(of: path, in: &s, at: time)
        }
    }

    public func rename(_ oldPath: String, to newPath: String) async throws {
        let old = RemotePath.normalize(oldPath)
        let new = RemotePath.normalize(newPath)
        try await enter(.rename)
        let time = Self.truncate(clock())
        try state.withLock { s in
            guard s.nodes[old] != nil, old != RemotePath.rootPath else { throw RemoteError.notFound(path: old) }
            guard s.nodes[new] == nil else { throw RemoteError.alreadyExists(path: new) }
            let newParent = RemotePath.parent(of: new)
            guard s.nodes[newParent]?.isDirectory == true else { throw RemoteError.notFound(path: newParent) }
            guard !Self.isAncestor(old, of: new) else {
                throw RemoteError.other("Can't move \(old) into itself")
            }
            Self.move(old, to: new, in: &s)
            Self.touchParent(of: old, in: &s, at: time)
            Self.touchParent(of: new, in: &s, at: time)
        }
    }

    // MARK: - Internals

    /// Counts the call, applies latency, then offline state and queued faults.
    private func enter(_ operation: Operation) async throws {
        let latency = state.withLock { s -> Duration? in
            s.calls[operation, default: 0] += 1
            return s.latency[operation] ?? s.defaultLatency
        }
        if Task.isCancelled { throw RemoteError.cancelled }
        if let latency {
            do {
                try await Task.sleep(for: latency)
            } catch {
                throw RemoteError.cancelled
            }
        }
        let fault = state.withLock { s -> RemoteError? in
            if s.offline { return .connectionLost("offline") }
            guard var queue = s.queuedFaults[operation], !queue.isEmpty else { return nil }
            let error = queue.removeFirst()
            s.queuedFaults[operation] = queue.isEmpty ? nil : queue
            return error
        }
        if let fault { throw fault }
    }

    private static func truncate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    private static func item(_ path: String, _ node: Node) -> RemoteItem {
        switch node {
        case .file(let data, let modifiedAt, let permissions):
            return RemoteItem(path: path, name: RemotePath.filename(of: path), kind: .file,
                              size: Int64(data.count), modifiedAt: modifiedAt, permissions: permissions)
        case .directory(let modifiedAt, let permissions):
            return RemoteItem(path: path, name: RemotePath.filename(of: path), kind: .directory,
                              size: 0, modifiedAt: modifiedAt, permissions: permissions)
        }
    }

    private static func children(of path: String, in s: State) -> [String] {
        s.nodes.keys.filter { $0 != RemotePath.rootPath && RemotePath.parent(of: $0) == path }
    }

    private static func isAncestor(_ ancestor: String, of path: String) -> Bool {
        ancestor == RemotePath.rootPath ? path != ancestor : path.hasPrefix(ancestor + "/")
    }

    private static func removeSubtree(_ path: String, in s: inout State) {
        s.nodes = s.nodes.filter { $0.key != path && !isAncestor(path, of: $0.key) }
    }

    private static func move(_ old: String, to new: String, in s: inout State) {
        var moved: [String: Node] = [:]
        for (key, node) in s.nodes where key == old || isAncestor(old, of: key) {
            moved[new + String(key.dropFirst(old.count))] = node
        }
        removeSubtree(old, in: &s)
        s.nodes.merge(moved) { _, new in new }
    }

    private static func makeDirectories(_ path: String, in s: inout State, at time: Date) {
        guard path != RemotePath.rootPath else { return }
        switch s.nodes[path] {
        case .directory?:
            return
        case .file?:
            s.nodes[path] = nil
        case nil:
            break
        }
        makeDirectories(RemotePath.parent(of: path), in: &s, at: time)
        s.nodes[path] = .directory(modifiedAt: time, permissions: 0o755)
        touchParent(of: path, in: &s, at: time)
    }

    private static func touchParent(of path: String, in s: inout State, at time: Date) {
        let parent = RemotePath.parent(of: path)
        if case .directory(_, let permissions)? = s.nodes[parent] {
            s.nodes[parent] = .directory(modifiedAt: time, permissions: permissions)
        }
    }
}
