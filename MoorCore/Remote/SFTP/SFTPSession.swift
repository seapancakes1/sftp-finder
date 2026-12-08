import Foundation
@preconcurrency import Citadel
import NIOCore
import os

/// Exactly one SSH connection plus one SFTP channel, implementing
/// `RemoteFileSystem` with the guarantees the contract asks for:
///
/// - **One operation at a time.** Operations queue on a FIFO lock and run
///   to completion (open, read loop, close…) before the next starts.
/// - **Health.** Before each operation the session checks it is still
///   connected; `onDisconnect`, a deadline or a cancellation marks it dead.
///   A dead session fails fast with `.connectionLost` and never revives.
/// - **Deadlines.** Metadata operations get `metadataDeadline` per server
///   round trip; transfers get `transferIdleDeadline` without a completed
///   chunk. When one expires, or the calling Task is cancelled mid-operation,
///   the SSH connection is closed (failing every in-flight request) and the
///   operation throws `.timedOut` or `.cancelled`. A half-open TCP
///   connection never fails a request on its own; this is what stops it.
/// - **Streaming.** Downloads pipeline `downloadPipelineDepth` reads of
///   `downloadChunkSize` into a FileHandle; uploads pipeline writes of
///   `uploadChunkSize` read from a FileHandle. Neither buffers the file.
/// - **Atomic uploads** via a temporary sibling and rename (see `upload`).
///
/// Citadel's `listDirectory` never closes the directory handle it opens, so
/// every listing leaks one file descriptor in the server's sftp-server
/// process until the session ends (verified: 1,200 listings left 1,200 open
/// descriptors). Servers with a 256 or 1,024 descriptor limit would start
/// failing listings, so after `maxDirectoryListings` the session reports
/// `isReusable == false` and the pool retires it.
public final class SFTPSession: RemoteSession, Sendable {
    public struct Configuration: Sendable {
        public var connectionID: UUID
        public var host: String
        public var port: Int
        public var username: String
        /// TCP connect + SSH handshake + authentication + SFTP subsystem.
        public var connectDeadline: Duration = .seconds(30)
        /// Per server round trip of a metadata operation.
        public var metadataDeadline: Duration = .seconds(20)
        /// A whole folder listing (realpath, opendir and one readdir per
        /// ~100 entries, with no progress visible in between). Long enough
        /// for ~60k entries at 100 ms per round trip.
        public var listingDeadline: Duration = .seconds(60)
        /// Longest a transfer may go without a chunk completing.
        public var transferIdleDeadline: Duration = .seconds(30)
        public var downloadChunkSize: Int = 64 * 1024
        public var downloadPipelineDepth: Int = 4
        /// Citadel slices writes to 32,000 bytes (swift-nio-ssh #99), so one
        /// chunk of this size is exactly one SSH_FXP_WRITE.
        public var uploadChunkSize: Int = 32_000
        public var uploadPipelineDepth: Int = 8
        /// See the type doc: Citadel leaks a directory handle per listing.
        public var maxDirectoryListings: Int = 200

        public init(connectionID: UUID, host: String, port: Int, username: String) {
            self.connectionID = connectionID
            self.host = host
            self.port = port
            self.username = username
        }

        public init(connection: ServerConnection) {
            self.init(connectionID: connection.id, host: connection.host, port: connection.port, username: connection.username)
        }

        var endpoint: String { "\(host):\(port)" }
    }

    private struct State {
        var dead = false
        var deathReason = ""
        var listings = 0
    }

    public let configuration: Configuration
    /// The host key presented during this session's handshake.
    public let hostKeyFingerprint: HostKeyFingerprint?
    /// True when this connect trusted the host key for the first time and
    /// stored it (trust on first use).
    public let trustedHostKeyOnFirstUse: Bool

    private let ssh: UncheckedSendableBox<SSHClient>
    private let sftp: Citadel.SFTPClient
    private let lock = AsyncFIFOLock()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(
        configuration: Configuration,
        ssh: SSHClient,
        sftp: Citadel.SFTPClient,
        fingerprint: HostKeyFingerprint?,
        trustedOnFirstUse: Bool
    ) {
        self.configuration = configuration
        self.ssh = UncheckedSendableBox(ssh)
        self.sftp = sftp
        self.hostKeyFingerprint = fingerprint
        self.trustedHostKeyOnFirstUse = trustedOnFirstUse
    }

    // MARK: - Connect

    /// Connects, authenticates and opens the SFTP subsystem within
    /// `connectDeadline`. Unknown host keys are trusted on first use and
    /// stored in `knownHosts`; a changed key throws `.hostKeyMismatch`.
    public static func connect(
        configuration: Configuration,
        credentials: ResolvedCredentials,
        knownHosts: KnownHostStore
    ) async throws -> SFTPSession {
        let endpoint = configuration.endpoint
        let auth: SSHAuthenticationMethod
        do {
            auth = try SSHAuthBuilder.buildMethod(username: configuration.username, resolved: credentials)
        } catch {
            throw RemoteErrorClassifier.classifyConnect(error, endpoint: endpoint)
        }
        // SSHAuthenticationMethod isn't Sendable; Citadel only touches it on
        // the connection's event loop during the handshake.
        let authBox = UncheckedSendableBox(auth)
        let validator = HostKeyValidator(
            store: knownHosts,
            connectionID: configuration.connectionID,
            host: configuration.host,
            port: configuration.port
        )
        var settings = SSHClientSettings(
            host: configuration.host,
            port: configuration.port,
            authenticationMethod: { authBox.value },
            hostKeyValidator: .custom(validator)
        )
        settings.connectTimeout = TimeAmount(min(configuration.connectDeadline, .seconds(30)))

        let attempt = Task { () throws -> Established in
            let client = try await SSHClient.connect(to: settings)
            do {
                let sftp = try await client.openSFTP()
                return Established(ssh: UncheckedSendableBox(client), sftp: sftp)
            } catch {
                try? await client.close()
                throw error
            }
        }

        let established: Established
        do {
            established = try await DeadlineRace.value(
                of: attempt,
                limit: configuration.connectDeadline,
                timeoutError: .unreachable("\(endpoint): timed out connecting"),
                onAbandon: { late in
                    // Finished after we gave up: don't leak an authenticated connection.
                    try? await late.ssh.value.close()
                }
            )
        } catch {
            // Known leak (verified against OpenSSH): when Citadel 0.12.1's
            // handshake fails (auth rejected, host key mismatch, its 10 s
            // login timeout), SSHClient.connect throws without closing the
            // TCP channel it opened, and doesn't expose it. The socket
            // lingers until the server drops it (OpenSSH LoginGraceTime,
            // 120 s by default). Citadel's `connect(on:)` would let us own
            // the channel, but it adds handlers through `syncOperations`
            // off the event loop, and `settings.channelHandlers` is never
            // installed. Connect backoff in RemoteSessionPool bounds how
            // many can pile up.
            // TODO(verify): fix upstream (close the channel when
            // `authenticated` fails) or give each session its own
            // EventLoopGroup and shut it down on failure.
            throw RemoteErrorClassifier.classifyConnect(error, endpoint: endpoint)
        }

        let trustedOnFirstUse: Bool
        if case .newHost = validator.outcome {
            trustedOnFirstUse = validator.persistIfNeeded() != nil
        } else {
            trustedOnFirstUse = false
        }
        let session = SFTPSession(
            configuration: configuration,
            ssh: established.ssh.value,
            sftp: established.sftp,
            fingerprint: validator.capturedFingerprint,
            trustedOnFirstUse: trustedOnFirstUse
        )
        established.ssh.value.onDisconnect { [weak session] in
            session?.markDead("the server closed the connection")
        }
        MoorLog.sftp.info("SFTP session connected to \(endpoint, privacy: .public)")
        return session
    }

    private struct Established: Sendable {
        let ssh: UncheckedSendableBox<SSHClient>
        let sftp: Citadel.SFTPClient
    }

    // MARK: - Health

    /// Connected and not marked dead.
    public var isHealthy: Bool {
        let dead = state.withLock { $0.dead }
        return !dead && ssh.value.isConnected && sftp.isActive
    }

    public var isReusable: Bool {
        let listings = state.withLock { $0.listings }
        return isHealthy && listings < configuration.maxDirectoryListings
    }

    public func close(immediately: Bool) async {
        if !immediately {
            // Let queued operations finish; each is bounded by its deadline.
            do {
                try await lock.acquire()
                defer { lock.release() }
                await closeNow(reason: "closed")
            } catch {
                await closeNow(reason: "closed")
            }
        } else {
            await closeNow(reason: "closed")
        }
    }

    private func closeNow(reason: String) async {
        markDead(reason)
        try? await ssh.value.close()
    }

    private func markDead(_ reason: String) {
        state.withLock {
            if !$0.dead {
                $0.dead = true
                $0.deathReason = reason
            }
        }
    }

    /// Deadline expired or the caller cancelled: fail everything in flight.
    private func abort(_ reason: String) {
        markDead(reason)
        let client = ssh
        Task { try? await client.value.close() }
    }

    // MARK: - Operation runner

    private enum DeadlineKind {
        case metadata
        case listing
        case transfer
    }

    private func perform<T>(
        _ operation: String,
        path: String,
        _ kind: DeadlineKind,
        _ body: (OperationWatchdog) async throws -> T
    ) async throws -> T {
        if Task.isCancelled { throw RemoteError.cancelled }
        do {
            try await lock.acquire()
        } catch {
            throw RemoteError.cancelled
        }
        defer { lock.release() }

        guard isHealthy else {
            let reason = state.withLock { $0.deathReason }
            throw RemoteSessionClosedBeforeSending(
                reason: "\(configuration.endpoint): \(reason.isEmpty ? "the connection closed" : reason)")
        }
        if Task.isCancelled { throw RemoteError.cancelled }

        let limit: Duration
        switch kind {
        case .metadata: limit = configuration.metadataDeadline
        case .listing: limit = configuration.listingDeadline
        case .transfer: limit = configuration.transferIdleDeadline
        }
        let watchdog = OperationWatchdog(limit: limit) { [weak self] in
            self?.abort("\(operation) was aborted")
        }
        watchdog.start()
        defer { watchdog.stop() }

        do {
            return try await withTaskCancellationHandler {
                try await body(watchdog)
            } onCancel: {
                watchdog.cancel()
            }
        } catch {
            switch watchdog.trip {
            case .timedOut:
                MoorLog.sftp.error("SFTP \(operation, privacy: .public) timed out on \(self.configuration.endpoint, privacy: .public); closing the session")
                throw RemoteError.timedOut(operation: operation)
            case .cancelled:
                throw RemoteError.cancelled
            case .none:
                let remote = RemoteErrorClassifier.classify(error, operation: operation, path: path)
                if remote.invalidatesSession {
                    abort("\(operation) lost the connection")
                }
                throw remote
            }
        }
    }

    // MARK: - RemoteFileSystem

    public func list(_ path: String) async throws -> [RemoteItem] {
        let path = RemotePath.normalize(path)
        return try await perform("list", path: path, .listing) { watchdog in
            let entries = try await rawList(path)
            watchdog.progressed()
            var items: [RemoteItem] = []
            items.reserveCapacity(entries.count)
            for entry in entries {
                guard entry.kind == .symlink else {
                    items.append(entry)
                    continue
                }
                do {
                    let target = try await sftp.getAttributes(at: entry.path)
                    items.append(Self.item(path: entry.path, attributes: target, longname: nil))
                } catch let error where Self.statusCode(of: error) != nil {
                    items.append(entry) // dangling or unreadable link
                }
                watchdog.progressed()
            }
            return items
        }
    }

    public func listUnresolved(_ path: String) async throws -> [RemoteItem] {
        let path = RemotePath.normalize(path)
        return try await perform("list", path: path, .listing) { _ in
            try await rawList(path)
        }
    }

    public func stat(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await perform("stat", path: path, .metadata) { _ in
            Self.item(path: path, attributes: try await sftp.getAttributes(at: path), longname: nil)
        }
    }

    @discardableResult
    public func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await perform("download", path: path, .transfer) { watchdog in
            let attributes = try await sftp.getAttributes(at: path)
            let item = Self.item(path: path, attributes: attributes, longname: nil)
            guard item.kind != .directory else { throw RemoteError.wrongKind(path: path) }
            watchdog.progressed()

            let output = try Self.openForWriting(localURL)
            defer { try? output.close() }

            let file = UncheckedSendableBox(try await sftp.openFile(filePath: path, flags: .read))
            watchdog.progressed()
            do {
                var total: Int64 = 0
                let reader = PipelinedReader(chunkSize: configuration.downloadChunkSize, depth: configuration.downloadPipelineDepth)
                try await reader.run(
                    expectedSize: attributes.size,
                    read: { offset, length in
                        let buffer = try await file.value.read(from: offset, length: length)
                        return Data(buffer.readableBytesView)
                    },
                    readCompleted: { watchdog.progressed() },
                    deliver: { data in
                        try output.write(contentsOf: data)
                        total += Int64(data.count)
                        progress?(total)
                    }
                )
            } catch {
                try? await file.value.close()
                throw error
            }
            try await file.value.close()
            return item
        }
    }

    @discardableResult
    public func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        let name = RemotePath.filename(of: path)
        return try await upload(from: localURL, to: path, temporaryName: RemoteTempNaming.temporaryName(for: name), progress: progress)
    }

    /// Atomic replace:
    /// 1. stat the target. A directory there is `.wrongKind`; an existing
    ///    file's permission bits are carried over to the new file.
    /// 2. Create `temporaryName` next to it exclusively (O_EXCL) and stream
    ///    the local file into it.
    /// 3. Rename it over the target. OpenSSH (SFTP v3) refuses to rename
    ///    onto an existing file, so if the rename fails and the target
    ///    exists, rename the target aside, rename the new file into place,
    ///    then delete the old one; if the second rename fails, put the old
    ///    file back. The old file is never deleted before the new one is in
    ///    place. Between the two renames other clients briefly see no file:
    ///    SFTP v3 has no atomic replace, and Citadel doesn't expose OpenSSH's
    ///    posix-rename@openssh.com extension.
    /// 4. stat the target and return it.
    /// On failure the temporary file is removed on a fresh deadline if the
    /// session is still usable. After a cancellation or timeout the session
    /// is closed and can't; `RemoteSessionPool` removes it over another
    /// session.
    @discardableResult
    public func upload(from localURL: URL, to path: String, temporaryName: String, progress: TransferProgress?) async throws -> RemoteItem {
        let target = RemotePath.normalize(path)
        guard target != RemotePath.rootPath else { throw RemoteError.wrongKind(path: target) }

        return try await perform("upload", path: target, .transfer) { watchdog in
            let input = try Self.openForReading(localURL)
            defer { try? input.close() }

            var preservedPermissions: UInt32?
            // Where the bytes go: the target itself, or the file it links to.
            var destination = target
            if let existing = try await probe(target) {
                if Self.kind(of: existing, longname: nil) == .directory {
                    throw RemoteError.wrongKind(path: target)
                }
                preservedPermissions = existing.permissions.map { $0 & 0o7777 }
                destination = await linkDestination(of: target)
            }
            watchdog.progressed()
            let parent = RemotePath.parent(of: destination)
            let tempPath = RemotePath.appending(temporaryName, to: parent)

            var tempExists = false
            var tempComplete = false
            do {
                let file: SFTPFile
                do {
                    file = try await sftp.openFile(filePath: tempPath, flags: [.write, .create, .forceCreate])
                } catch let error where Self.statusCode(of: error) == .noSuchFile {
                    throw RemoteError.notFound(path: parent)
                }
                tempExists = true
                watchdog.progressed()

                let handle = UncheckedSendableBox(file)
                do {
                    try await writeAll(from: input, to: handle, watchdog: watchdog, progress: progress)
                    if let permissions = preservedPermissions {
                        var attributes = SFTPFileAttributes()
                        attributes.permissions = permissions
                        // Best effort: some servers refuse fsetstat.
                        do {
                            try await file.setAttributes(to: attributes)
                        } catch let error where Self.statusCode(of: error) != nil {
                        }
                    }
                } catch {
                    try? await file.close()
                    throw error
                }
                try await file.close()
                watchdog.progressed()

                tempComplete = true
                try await renameReplacing(tempPath, destination, watchdog: watchdog)
                tempExists = false
                watchdog.progressed()
                return Self.item(path: target, attributes: try await sftp.getAttributes(at: target), longname: nil)
            } catch {
                if tempExists, watchdog.trip == .none, isHealthy {
                    watchdog.reset(limit: configuration.metadataDeadline)
                    // A complete upload is the only copy of the new content
                    // when the target is gone (a replace that couldn't put
                    // the old file back): keep it then.
                    let targetPresent = (try? await probe(destination)) != nil
                    if !tempComplete || targetPresent {
                        try? await sftp.remove(at: tempPath)
                    }
                }
                throw error
            }
        }
    }

    @discardableResult
    public func createDirectory(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await perform("createDirectory", path: path, .metadata) { watchdog in
            do {
                try await sftp.createDirectory(atPath: path)
            } catch let error where Self.statusCode(of: error) != nil {
                // OpenSSH reports EEXIST as plain FAILURE.
                watchdog.progressed()
                if try await existsUnresolved(path) {
                    throw RemoteError.alreadyExists(path: path)
                }
                if Self.statusCode(of: error) == .noSuchFile {
                    throw RemoteError.notFound(path: RemotePath.parent(of: path))
                }
                throw error
            }
            watchdog.progressed()
            return Self.item(path: path, attributes: try await sftp.getAttributes(at: path), longname: nil)
        }
    }

    public func removeFile(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await perform("removeFile", path: path, .metadata) { watchdog in
            do {
                try await sftp.remove(at: path)
            } catch let error where Self.statusCode(of: error) != nil && Self.statusCode(of: error) != .noSuchFile {
                // unlink() on a directory: EISDIR (FAILURE) on Linux, EPERM
                // (PERMISSION_DENIED) on macOS. Ask the parent what's there,
                // so a symlink to a directory isn't mistaken for one.
                watchdog.progressed()
                if try await unresolvedKind(of: path) == .directory {
                    throw RemoteError.wrongKind(path: path)
                }
                throw error
            }
        }
    }

    public func removeDirectory(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await perform("removeDirectory", path: path, .metadata) { watchdog in
            do {
                try await sftp.rmdir(at: path)
            } catch let error where Self.statusCode(of: error) != nil {
                watchdog.progressed()
                guard let kind = try await unresolvedKind(of: path) else {
                    throw RemoteError.notFound(path: path)
                }
                // OpenSSH reports ENOTDIR as NO_SUCH_FILE.
                guard kind == .directory else { throw RemoteError.wrongKind(path: path) }
                watchdog.progressed()
                let children = try await rawList(path)
                if !children.isEmpty {
                    throw RemoteError.notEmpty(path: path)
                }
                throw error
            }
        }
    }

    public func removeRecursively(_ path: String) async throws {
        try await RemoteTreeRemover.removeRecursively(path, using: self)
    }

    public func rename(_ oldPath: String, to newPath: String) async throws {
        let old = RemotePath.normalize(oldPath)
        let new = RemotePath.normalize(newPath)
        try await perform("rename", path: old, .metadata) { watchdog in
            // SFTP v3 doesn't define whether rename overwrites, so check.
            if try await destinationOccupied(old: old, new: new) {
                throw RemoteError.alreadyExists(path: new)
            }
            watchdog.progressed()
            do {
                try await sftp.rename(at: old, to: new)
            } catch let error where Self.statusCode(of: error) != nil {
                watchdog.progressed()
                guard try await existsUnresolved(old) else {
                    throw RemoteError.notFound(path: old)
                }
                if try await destinationOccupied(old: old, new: new) {
                    throw RemoteError.alreadyExists(path: new)
                }
                if Self.statusCode(of: error) == .noSuchFile {
                    throw RemoteError.notFound(path: RemotePath.parent(of: new))
                }
                if Self.isCaseOnlyRename(old, new) {
                    // OpenSSH's sftp-server renames files with link() +
                    // unlink() and refuses directories whose target stats
                    // as existing, so on a case-insensitive volume (macOS,
                    // Windows) a case-only rename always fails. Go through a
                    // temporary name instead.
                    watchdog.progressed()
                    try await renameViaTemporary(old, new, watchdog: watchdog, original: error)
                    return
                }
                throw error
            }
        }
    }

    private static func isCaseOnlyRename(_ old: String, _ new: String) -> Bool {
        old != new && old.lowercased() == new.lowercased()
    }

    /// `old` → hidden temporary sibling → `new`. If the second step fails,
    /// moves the item back to `old` before rethrowing `original`.
    private func renameViaTemporary(_ old: String, _ new: String, watchdog: OperationWatchdog, original: any Error) async throws {
        let temp = RemotePath.appending(RemoteTempNaming.temporaryName(for: RemotePath.filename(of: new)), to: RemotePath.parent(of: old))
        do {
            try await sftp.rename(at: old, to: temp)
        } catch let error where Self.statusCode(of: error) != nil {
            throw original
        }
        watchdog.progressed()
        do {
            try await sftp.rename(at: temp, to: new)
        } catch let error where Self.statusCode(of: error) != nil {
            watchdog.progressed()
            try? await sftp.rename(at: temp, to: old)
            throw error
        }
    }

    // MARK: - Steps (inside an operation; the caller holds the lock)

    /// Lists without following symlinks. OpenSSH lstat()s directory entries.
    private func rawList(_ path: String) async throws -> [RemoteItem] {
        state.withLock { $0.listings += 1 }
        let names: [SFTPMessage.Name]
        do {
            names = try await sftp.listDirectory(atPath: path)
        } catch let error where Self.statusCode(of: error) == .noSuchFile {
            // OpenSSH maps ENOTDIR to NO_SUCH_FILE: tell "missing" from "a file".
            if let attributes = try await probe(path), Self.kind(of: attributes, longname: nil) != .directory {
                throw RemoteError.wrongKind(path: path)
            }
            // Mapped here, not by the classifier, so callers probing a
            // parent (unresolvedKind) can tell "parent missing" apart.
            throw RemoteError.notFound(path: path)
        }
        var items: [RemoteItem] = []
        for name in names {
            for component in name.components where component.filename != "." && component.filename != ".." {
                items.append(Self.item(
                    path: RemotePath.appending(component.filename, to: path),
                    attributes: component.attributes,
                    longname: component.longname
                ))
            }
        }
        return items
    }

    /// stat that returns nil for "no such file" and throws anything else.
    private func probe(_ path: String) async throws -> SFTPFileAttributes? {
        do {
            return try await sftp.getAttributes(at: path)
        } catch let error where Self.statusCode(of: error) == .noSuchFile {
            return nil
        }
    }

    /// The kind of the entry itself, symlinks not followed, from the
    /// parent's listing. nil when there is no such entry.
    private func unresolvedKind(of path: String) async throws -> RemoteItemKind? {
        guard path != RemotePath.rootPath else { return .directory }
        let name = RemotePath.filename(of: path)
        let siblings: [RemoteItem]
        do {
            siblings = try await rawList(RemotePath.parent(of: path))
        } catch RemoteError.notFound {
            return nil
        } catch RemoteError.wrongKind {
            return nil
        }
        return siblings.first(where: { $0.name == name })?.kind
    }

    /// True if anything, including a dangling symlink, is at `path`.
    private func existsUnresolved(_ path: String) async throws -> Bool {
        if try await probe(path) != nil { return true }
        return try await unresolvedKind(of: path) != nil
    }

    /// Whether renaming `old` to `new` would overwrite something. A
    /// case-only rename on a case-insensitive server stats `new` as `old`
    /// itself, so for those only an exact name match in the listing counts.
    private func destinationOccupied(old: String, new: String) async throws -> Bool {
        if Self.isCaseOnlyRename(old, new) {
            return try await exactNameListed(new)
        }
        return try await existsUnresolved(new)
    }

    private func exactNameListed(_ path: String) async throws -> Bool {
        let name = RemotePath.filename(of: path)
        let siblings = try await rawList(RemotePath.parent(of: path))
        return siblings.contains(where: { $0.name == name })
    }

    /// Saving over a symlink must change the file it points to, not
    /// replace the link with a regular file. When realpath(target) differs
    /// from realpath(parent)/name the target is a link: upload to where it
    /// points. Servers whose realpath doesn't resolve links (it's only
    /// required to canonicalize) answer the same path both ways, and keep
    /// the old behaviour. Two extra round trips, only when overwriting.
    /// TODO: FTPFileSystem.moveOver still replaces a link (FTP has no
    /// portable way to resolve one).
    private func linkDestination(of target: String) async -> String {
        guard let real = try? await sftp.getRealPath(atPath: target),
              let realParent = try? await sftp.getRealPath(atPath: RemotePath.parent(of: target))
        else { return target }
        let direct = RemotePath.appending(RemotePath.filename(of: target), to: RemotePath.normalize(realParent))
        let resolved = RemotePath.normalize(real)
        return resolved == direct ? target : resolved
    }

    private func renameReplacing(_ temp: String, _ target: String, watchdog: OperationWatchdog) async throws {
        do {
            try await sftp.rename(at: temp, to: target)
        } catch let error where Self.statusCode(of: error) != nil {
            // Refused because the target exists? Then replace it, without
            // ever deleting the old file before the new one is in place.
            watchdog.progressed()
            guard let existing = try await probe(target) else { throw error }
            if Self.kind(of: existing, longname: nil) == .directory {
                throw RemoteError.wrongKind(path: target)
            }
            let aside = RemotePath.appending(
                RemoteTempNaming.temporaryName(for: RemotePath.filename(of: target)),
                to: RemotePath.parent(of: target))
            // If this fails (e.g. renames aren't allowed), nothing changed.
            try await sftp.rename(at: target, to: aside)
            watchdog.progressed()
            do {
                try await sftp.rename(at: temp, to: target)
            } catch {
                // Put the old file back. If even that fails, both copies stay
                // under hidden names and the caller keeps the new one.
                try? await sftp.rename(at: aside, to: target)
                throw error
            }
            watchdog.progressed()
            try? await sftp.remove(at: aside)
        }
    }

    private func writeAll(
        from input: FileHandle,
        to file: UncheckedSendableBox<SFTPFile>,
        watchdog: OperationWatchdog,
        progress: TransferProgress?
    ) async throws {
        let chunkSize = max(1, configuration.uploadChunkSize)
        let depth = max(1, configuration.uploadPipelineDepth)
        try await withThrowingTaskGroup(of: Int.self) { group in
            var offset: UInt64 = 0
            var inFlight = 0
            var exhausted = false
            var total: Int64 = 0
            while true {
                while !exhausted && inFlight < depth {
                    guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                        exhausted = true
                        break
                    }
                    var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
                    buffer.writeBytes(chunk)
                    let at = offset
                    let count = chunk.count
                    offset += UInt64(count)
                    inFlight += 1
                    group.addTask {
                        try await file.value.write(buffer, at: at)
                        return count
                    }
                }
                guard let written = try await group.next() else { return }
                inFlight -= 1
                total += Int64(written)
                watchdog.progressed()
                progress?(total)
            }
        }
    }

    // MARK: - Attribute mapping

    static func statusCode(of error: any Error) -> SFTPStatusCode? {
        if let status = error as? SFTPMessage.Status { return status.errorCode }
        if case .errorStatus(let status)? = error as? Citadel.SFTPError { return status.errorCode }
        return nil
    }

    static func kind(of attributes: SFTPFileAttributes, longname: String?) -> RemoteItemKind {
        if let permissions = attributes.permissions {
            switch permissions & 0o170000 {
            case 0o040000: return .directory
            case 0o100000: return .file
            case 0o120000: return .symlink
            case 0: break // no type bits; fall back to the long name
            default: return .other
            }
        }
        switch longname?.first {
        case "d": return .directory
        case "l": return .symlink
        case "-", nil: return .file
        default: return .other
        }
    }

    static func item(path: String, attributes: SFTPFileAttributes, longname: String?) -> RemoteItem {
        let kind = kind(of: attributes, longname: longname)
        return RemoteItem(
            path: path,
            name: RemotePath.filename(of: path),
            kind: kind,
            size: attributes.size.map { Int64(clamping: $0) } ?? 0,
            modifiedAt: attributes.accessModificationTime.map {
                Date(timeIntervalSince1970: $0.modificationTime.timeIntervalSince1970.rounded(.down))
            },
            permissions: attributes.permissions.map { UInt16(truncatingIfNeeded: $0 & 0o7777) }
        )
    }

    // MARK: - Local files

    private static func openForWriting(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw RemoteError.other("Couldn't create the local file \(url.path)")
        }
        do {
            return try FileHandle(forWritingTo: url)
        } catch {
            throw RemoteError.other("Couldn't open the local file \(url.path): \(error.localizedDescription)")
        }
    }

    private static func openForReading(_ url: URL) throws -> FileHandle {
        do {
            return try FileHandle(forReadingFrom: url)
        } catch {
            throw RemoteError.other("Couldn't read the local file \(url.path): \(error.localizedDescription)")
        }
    }
}

extension SFTPSession: RemoteTreeRemovalSteps {}

/// Factory for `RemoteSessionPool`.
public struct SFTPSessionFactory: RemoteSessionFactory {
    public let configuration: SFTPSession.Configuration
    public let knownHosts: KnownHostStore

    public init(configuration: SFTPSession.Configuration, knownHosts: KnownHostStore) {
        self.configuration = configuration
        self.knownHosts = knownHosts
    }

    public func makeSession(credentials: ResolvedCredentials) async throws -> any RemoteSession {
        try await SFTPSession.connect(configuration: configuration, credentials: credentials, knownHosts: knownHosts)
    }
}

/// Carries a non-Sendable Citadel object across tasks. Used only where the
/// object is safe in practice: `SSHClient` (state set at construction;
/// `close()`/`isConnected` go through the NIO channel, which is
/// thread-safe) and `SFTPFile` (reads only its immutable handle and its
/// Sendable `SFTPClient`; `close()` is called after all other requests on
/// it have completed).
struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
