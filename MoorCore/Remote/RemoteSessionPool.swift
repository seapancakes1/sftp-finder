import Foundation

/// What the pool currently believes about the server.
public enum ConnectionHealth: Sendable, Equatable {
    /// Nothing has been tried yet, or failures were reset.
    case unknown
    case online(since: Date)
    /// Connecting failed for a reason other than credentials. The pool is
    /// backing off; see `RemoteSessionPool`.
    case offline(RemoteError, since: Date)
    /// The server rejected the credentials. Permanent until the user edits
    /// the connection (then call `resetFailures()`).
    case authFailed(String)
    /// The server's host key differs from the trusted one.
    case hostKeyMismatch
}

/// The `RemoteFileSystem` callers actually use: it owns a few sessions to
/// one server and adds reconnects, retries and backoff on top.
///
/// **Lanes.** One control session runs list, stat, createDirectory,
/// removeFile, removeDirectory, rename and removeRecursively; it queues
/// them FIFO. Up to `maxTransferSessions` transfer sessions run downloads
/// and uploads, one transfer each; when all are busy a transfer waits for
/// one to free up. Transfers never use the control session, so a large
/// download can't hold up a listing. Sessions connect lazily.
///
/// **Connects** are single-flight per session slot: concurrent callers
/// share one in-progress connect. Credentials are fetched afresh on every
/// connect, so an edited password is picked up.
///
/// **Retries.** An error with `invalidatesSession` (`.connectionLost`,
/// `.timedOut`) discards the session. list, stat, download and upload
/// (atomic, so repeatable) are then retried exactly once on a fresh
/// session. rename, removeFile, removeDirectory, createDirectory and
/// removeRecursively are never retried: the request may have reached the
/// server, and the caller has to check.
///
/// **Backoff.** After a connect fails with `.unreachable` (or any other
/// non-credential error), connects fail fast with that error for 1 s, then
/// 2 s, 4 s … up to 30 s after consecutive failures. After
/// `.authenticationFailed` or `.hostKeyMismatch` they fail fast for 5
/// minutes, or until `resetFailures()`, because servers ban clients that
/// keep retrying a bad login. A cancelled connect doesn't count.
///
/// **Upload cleanup.** If a session dies mid-upload (cancellation, timeout,
/// dropped connection) it can't remove its temporary file, so the pool
/// removes it over the control session in the background, best effort.
public actor RemoteSessionPool: RemoteFileSystem {
    public struct Configuration: Sendable {
        public var maxTransferSessions: Int
        public var initialBackoff: Duration
        public var maxBackoff: Duration
        public var credentialFailureCooldown: Duration

        public init(
            maxTransferSessions: Int = 2,
            initialBackoff: Duration = .seconds(1),
            maxBackoff: Duration = .seconds(30),
            credentialFailureCooldown: Duration = .seconds(300)
        ) {
            self.maxTransferSessions = max(1, maxTransferSessions)
            self.initialBackoff = initialBackoff
            self.maxBackoff = maxBackoff
            self.credentialFailureCooldown = credentialFailureCooldown
        }
    }

    public typealias CredentialsProvider = @Sendable () throws -> ResolvedCredentials
    public typealias HealthHandler = @Sendable (ConnectionHealth) -> Void

    private final class Slot {
        var session: (any RemoteSession)?
        var connecting: Task<any RemoteSession, Error>?
        var leased = false
    }

    private struct TransferWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<Int, Error>
    }

    private struct ConnectFailure {
        let error: RemoteError
        let retryAt: Date
        let window: TimeInterval
        let consecutive: Int
    }

    private enum Retry {
        case once
        case never
    }

    private let factory: any RemoteSessionFactory
    private let credentials: CredentialsProvider
    private let configuration: Configuration
    private let now: @Sendable () -> Date

    private let control = Slot()
    private let transfers: [Slot]
    private var transferWaiters: [TransferWaiter] = []
    private var nextWaiterID: UInt64 = 0
    private var failure: ConnectFailure?
    private var currentHealth: ConnectionHealth = .unknown
    private var healthHandler: HealthHandler?
    private var signInRejectionHandler: (@Sendable (RemoteError, Date) -> Void)?
    private var pendingCleanups: [PendingTemporaryCleanup] = []
    private var cleanupHandler: (@Sendable ([PendingTemporaryCleanup]) -> Void)?
    private var drainingCleanups = false
    private var isShutDown = false

    /// - Parameters:
    ///   - now: Clock for backoff windows and health timestamps; injectable for tests.
    ///   - onHealthChange: Called on the pool's executor whenever the
    ///     health *case* changes (not on every operation). Keep it short.
    public init(
        factory: any RemoteSessionFactory,
        credentials: @escaping CredentialsProvider,
        configuration: Configuration = Configuration(),
        now: @escaping @Sendable () -> Date = { Date() },
        onHealthChange: HealthHandler? = nil
    ) {
        self.factory = factory
        self.credentials = credentials
        self.configuration = configuration
        self.now = now
        self.healthHandler = onHealthChange
        self.transfers = (0..<configuration.maxTransferSessions).map { _ in Slot() }
    }

    // MARK: - Health

    public var health: ConnectionHealth { currentHealth }

    /// Replaces the health callback.
    public func setOnHealthChange(_ handler: HealthHandler?) {
        healthHandler = handler
    }

    /// Clears connect backoff and credential cooldown, e.g. after the user
    /// edits the connection. Health becomes `.unknown` until the next connect.
    public func resetFailures() {
        failure = nil
        switch currentHealth {
        case .offline, .authFailed, .hostKeyMismatch:
            setHealth(.unknown)
        case .unknown, .online:
            break
        }
    }

    /// See `SignInCooldownFileSystem.setSignInRejectionHandler`.
    public func setSignInRejectionHandler(_ handler: (@Sendable (RemoteError, Date) -> Void)?) {
        signInRejectionHandler = handler
    }

    /// See `SignInCooldownFileSystem.restoreSignInFailure`.
    public func restoreSignInFailure(_ error: RemoteError, failedAt: Date) {
        let window = Self.seconds(configuration.credentialFailureCooldown)
        let retryAt = failedAt.addingTimeInterval(window)
        let remaining = retryAt.timeIntervalSince(now())
        guard remaining > 0, remaining <= window else { return }
        switch error {
        case .authenticationFailed(let message):
            failure = ConnectFailure(error: error, retryAt: retryAt, window: window, consecutive: 1)
            setHealth(.authFailed(message))
        case .hostKeyMismatch:
            failure = ConnectFailure(error: error, retryAt: retryAt, window: window, consecutive: 1)
            setHealth(.hostKeyMismatch)
        default:
            return
        }
    }

    /// Closes every session and fails all later calls with `.cancelled`.
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        let waiters = transferWaiters
        transferWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: RemoteError.cancelled)
        }
        var sessions: [any RemoteSession] = []
        for slot in [control] + transfers {
            if let session = slot.session { sessions.append(session) }
            slot.session = nil
            slot.connecting?.cancel()
        }
        for session in sessions {
            await session.close(immediately: true)
        }
    }

    // MARK: - RemoteFileSystem

    public func list(_ path: String) async throws -> [RemoteItem] {
        let path = RemotePath.normalize(path)
        return try await onControl("list", path: path, retry: .once) { try await $0.list(path) }
    }

    public func stat(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await onControl("stat", path: path, retry: .once) { try await $0.stat(path) }
    }

    @discardableResult
    public func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await onTransfer("download", path: path) { try await $0.download(path, to: localURL, progress: progress) }
    }

    @discardableResult
    public func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        let target = RemotePath.normalize(path)
        let parent = RemotePath.parent(of: target)
        let name = RemotePath.filename(of: target)
        return try await onTransfer("upload", path: target) { session in
            let temporaryName = RemoteTempNaming.temporaryName(for: name)
            do {
                return try await session.upload(from: localURL, to: target, temporaryName: temporaryName, progress: progress)
            } catch {
                if !session.isReusable {
                    let size = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
                    self.removeOrphanedTemporary(RemotePath.appending(temporaryName, to: parent), target: target, completeSize: size)
                }
                throw error
            }
        }
    }

    @discardableResult
    public func createDirectory(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await onControl("createDirectory", path: path, retry: .never) { try await $0.createDirectory(path) }
    }

    public func removeFile(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await onControl("removeFile", path: path, retry: .never) { try await $0.removeFile(path) }
    }

    public func removeDirectory(_ path: String) async throws {
        let path = RemotePath.normalize(path)
        try await onControl("removeDirectory", path: path, retry: .never) { try await $0.removeDirectory(path) }
    }

    /// Driven step by step over the control lane, so a session retired or
    /// lost between steps is replaced and each step has its own deadline.
    /// Not retried as a whole, and no step is retried either.
    public func removeRecursively(_ path: String) async throws {
        try await RemoteTreeRemover.removeRecursively(path, using: ControlLaneSteps(pool: self))
    }

    public func rename(_ oldPath: String, to newPath: String) async throws {
        let old = RemotePath.normalize(oldPath)
        let new = RemotePath.normalize(newPath)
        try await onControl("rename", path: old, retry: .never) { try await $0.rename(old, to: new) }
    }

    fileprivate func listUnresolved(_ path: String) async throws -> [RemoteItem] {
        let path = RemotePath.normalize(path)
        return try await onControl("list", path: path, retry: .never) { try await $0.listUnresolved(path) }
    }

    fileprivate func statNoRetry(_ path: String) async throws -> RemoteItem {
        let path = RemotePath.normalize(path)
        return try await onControl("stat", path: path, retry: .never) { try await $0.stat(path) }
    }

    // MARK: - Lanes

    private func onControl<T: Sendable>(
        _ operation: String,
        path: String,
        retry: Retry,
        _ body: (any RemoteSession) async throws -> T
    ) async throws -> T {
        var attempt = 0
        var unsent = 0
        while true {
            let session = try await session(in: control)
            do {
                let value = try await body(session)
                noteOperationSucceeded()
                return value
            } catch {
                let remote = RemoteErrorClassifier.classify(error, operation: operation, path: path)
                if remote.invalidatesSession {
                    discard(session, from: control)
                    // Never reached the server (the session closed while this
                    // waited behind another request): safe to resend anything.
                    if error is RemoteSessionClosedBeforeSending, unsent < 2, !Task.isCancelled {
                        unsent += 1
                        continue
                    }
                    if case .once = retry, attempt == 0, !Task.isCancelled {
                        attempt += 1
                        continue
                    }
                }
                throw remote
            }
        }
    }

    private func onTransfer<T: Sendable>(
        _ operation: String,
        path: String,
        _ body: (any RemoteSession) async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            let index = try await leaseTransferSlot()
            let slot = transfers[index]
            do {
                let session = try await session(in: slot)
                do {
                    let value = try await body(session)
                    releaseTransferSlot(index)
                    noteOperationSucceeded()
                    return value
                } catch {
                    let remote = RemoteErrorClassifier.classify(error, operation: operation, path: path)
                    if remote.invalidatesSession {
                        discard(session, from: slot)
                    }
                    throw remote
                }
            } catch {
                releaseTransferSlot(index)
                let remote = RemoteErrorClassifier.classify(error, operation: operation, path: path)
                if remote.invalidatesSession, attempt == 0, !Task.isCancelled {
                    attempt += 1
                    continue
                }
                throw remote
            }
        }
    }

    private func leaseTransferSlot() async throws -> Int {
        if isShutDown { throw RemoteError.cancelled }
        // Prefer a slot that already has a live session.
        let free = transfers.indices.filter { !transfers[$0].leased }
        if let index = free.first(where: { transfers[$0].session?.isReusable == true }) ?? free.first {
            transfers[index].leased = true
            return index
        }
        nextWaiterID &+= 1
        let id = nextWaiterID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: RemoteError.cancelled)
                } else {
                    transferWaiters.append(TransferWaiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelTransferWaiter(id) }
        }
    }

    private func cancelTransferWaiter(_ id: UInt64) {
        guard let index = transferWaiters.firstIndex(where: { $0.id == id }) else { return }
        transferWaiters.remove(at: index).continuation.resume(throwing: RemoteError.cancelled)
    }

    /// Hands the slot straight to the longest waiter, or frees it.
    private func releaseTransferSlot(_ index: Int) {
        if !transferWaiters.isEmpty, !isShutDown {
            transferWaiters.removeFirst().continuation.resume(returning: index)
        } else {
            transfers[index].leased = false
        }
    }

    // MARK: - Sessions

    private func session(in slot: Slot) async throws -> any RemoteSession {
        if isShutDown { throw RemoteError.cancelled }
        if let existing = slot.session {
            if existing.isReusable { return existing }
            slot.session = nil
            // Dead sessions fail their queue fast anyway; retiring ones
            // (e.g. too many listings) finish what's queued first.
            Task { await existing.close(immediately: false) }
        }
        let connect: Task<any RemoteSession, Error>
        if let pending = slot.connecting {
            connect = pending
        } else {
            if let blocked = backoffError() { throw blocked }
            connect = Task { try await self.connect(into: slot) }
            slot.connecting = connect
        }
        // Waiting is cancellable; the connect itself carries on for the
        // other waiters and the slot.
        return try await DeadlineRace.value(
            of: connect,
            limit: nil,
            timeoutError: .cancelled,
            cancelTaskOnGiveUp: false,
            onAbandon: { _ in }
        )
    }

    private func connect(into slot: Slot) async throws -> any RemoteSession {
        let result: Result<any RemoteSession, RemoteError>
        do {
            let credentials = try credentials()
            result = .success(try await factory.makeSession(credentials: credentials))
        } catch {
            result = .failure(RemoteErrorClassifier.classifyConnect(error, endpoint: "connect"))
        }
        slot.connecting = nil
        switch result {
        case .success(let session):
            if isShutDown {
                await session.close(immediately: true)
                throw RemoteError.cancelled
            }
            slot.session = session
            failure = nil
            setHealth(.online(since: now()))
            drainCleanups()
            return session
        case .failure(let error):
            recordConnectFailure(error)
            throw error
        }
    }

    private func discard(_ session: any RemoteSession, from slot: Slot) {
        if let current = slot.session, current === session {
            slot.session = nil
        }
        Task { await session.close(immediately: true) }
    }

    /// Removes an upload's temporary file after its session died, over
    /// another session. A complete temporary file whose target is missing
    /// is the only copy of the new content (the session died mid-replace),
    /// so it stays. If the server can't be reached, the cleanup waits for
    /// the next successful connect (and the host can save it for a later
    /// process; `TemporaryCleanupRetrying`).
    /// TODO: when the target was a symlink, SFTPSession wrote the temporary
    /// file next to the file the link points to, so this looks in the wrong
    /// folder; the sync engine's sweep of stale temporaries catches it there.
    private func removeOrphanedTemporary(_ path: String, target: String, completeSize: Int64?) {
        guard !isShutDown else { return }
        addPendingCleanups([PendingTemporaryCleanup(path: path, target: target, completeSize: completeSize, since: now())])
        drainCleanups()
    }

    /// See `TemporaryCleanupRetrying`.
    public func setPendingCleanups(
        _ pending: [PendingTemporaryCleanup],
        onChange: (@Sendable ([PendingTemporaryCleanup]) -> Void)?
    ) {
        cleanupHandler = onChange
        addPendingCleanups(pending)
    }

    private func addPendingCleanups(_ added: [PendingTemporaryCleanup]) {
        let merged = TemporaryCleanup.merged(pendingCleanups, added)
        guard merged != pendingCleanups else { return }
        pendingCleanups = merged
        cleanupHandler?(merged)
    }

    private func finishCleanup(_ path: String) {
        let before = pendingCleanups.count
        pendingCleanups.removeAll { $0.path == path }
        if pendingCleanups.count != before { cleanupHandler?(pendingCleanups) }
    }

    /// Works through pending cleanups, oldest first, until one can't reach
    /// the server. Runs after a connect succeeds, so it never dials just to
    /// clean up.
    private func drainCleanups() {
        guard !drainingCleanups, !pendingCleanups.isEmpty, !isShutDown else { return }
        drainingCleanups = true
        let queue = pendingCleanups
        Task.detached { [weak self] in
            guard let self else { return }
            for cleanup in queue {
                let outcome = await TemporaryCleanup.run(
                    cleanup,
                    stat: { try await self.statNoRetry($0) },
                    remove: { try await self.removeFile($0) })
                guard outcome == .done else { break }
                await self.finishCleanup(cleanup.path)
            }
            await self.endDrain()
        }
    }

    private func endDrain() {
        drainingCleanups = false
    }

    // MARK: - Backoff and health

    private func backoffError() -> RemoteError? {
        guard let failure else { return nil }
        let remaining = failure.retryAt.timeIntervalSince(now())
        // remaining > window means the wall clock jumped backwards; don't
        // let that stretch the wait.
        guard remaining > 0, remaining <= failure.window else { return nil }
        return failure.error
    }

    private func recordConnectFailure(_ error: RemoteError) {
        let time = now()
        let consecutive = (failure?.consecutive ?? 0) + 1
        switch error {
        case .cancelled:
            return
        case .authenticationFailed(let message):
            let window = Self.seconds(configuration.credentialFailureCooldown)
            failure = ConnectFailure(error: error, retryAt: time.addingTimeInterval(window), window: window, consecutive: consecutive)
            setHealth(.authFailed(message))
            signInRejectionHandler?(error, time)
        case .hostKeyMismatch:
            let window = Self.seconds(configuration.credentialFailureCooldown)
            failure = ConnectFailure(error: error, retryAt: time.addingTimeInterval(window), window: window, consecutive: consecutive)
            setHealth(.hostKeyMismatch)
            signInRejectionHandler?(error, time)
        default:
            let initial = Self.seconds(configuration.initialBackoff)
            let cap = Self.seconds(configuration.maxBackoff)
            let window = min(cap, initial * pow(2, Double(min(consecutive - 1, 30))))
            failure = ConnectFailure(error: error, retryAt: time.addingTimeInterval(window), window: window, consecutive: consecutive)
            setHealth(.offline(error, since: time))
        }
    }

    /// A working session proves the server is reachable, but not that new
    /// logins work: credential failures stay until a connect succeeds or
    /// `resetFailures()`, and connect backoff is left alone.
    private func noteOperationSucceeded() {
        switch currentHealth {
        case .unknown, .offline:
            setHealth(.online(since: now()))
        case .online, .authFailed, .hostKeyMismatch:
            break
        }
    }

    /// Notifies only when the case changes; within a case the stored value
    /// is refreshed (e.g. a newer offline error) but `since` is kept.
    private func setHealth(_ new: ConnectionHealth) {
        let old = currentHealth
        switch (old, new) {
        case (.unknown, .unknown), (.online, .online), (.hostKeyMismatch, .hostKeyMismatch):
            return
        case (.offline(_, let since), .offline(let error, _)):
            currentHealth = .offline(error, since: since)
            return
        case (.authFailed, .authFailed):
            currentHealth = new
            return
        default:
            currentHealth = new
            healthHandler?(new)
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}

/// removeRecursively's steps, each its own control-lane operation.
private struct ControlLaneSteps: RemoteTreeRemovalSteps {
    let pool: RemoteSessionPool

    func stat(_ path: String) async throws -> RemoteItem { try await pool.statNoRetry(path) }
    func listUnresolved(_ path: String) async throws -> [RemoteItem] { try await pool.listUnresolved(path) }
    func removeFile(_ path: String) async throws { try await pool.removeFile(path) }
    func removeDirectory(_ path: String) async throws { try await pool.removeDirectory(path) }
}

/// Builds the `RemoteFileSystem` for a saved connection.
public enum RemoteFileSystems {
    /// One pool per server. `credentials` is called on every connect.
    /// Call `shutdown()` on the pool when the server's settings change.
    public static func makePool(
        connection: ServerConnection,
        credentials: @escaping @Sendable () throws -> ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore(),
        configuration: RemoteSessionPool.Configuration = RemoteSessionPool.Configuration(),
        onHealthChange: RemoteSessionPool.HealthHandler? = nil
    ) throws -> RemoteSessionPool {
        switch connection.networkProtocol {
        case .sftp:
            let factory = SFTPSessionFactory(
                configuration: SFTPSession.Configuration(connection: connection),
                knownHosts: knownHosts
            )
            return RemoteSessionPool(
                factory: factory,
                credentials: credentials,
                configuration: configuration,
                onHealthChange: onHealthChange
            )
        case .ftp, .ftps:
            throw RemoteError.other("FTP connections don't use a session pool; use RemoteFileSystems.make.")
        }
    }

    /// The file system for any saved connection: a session pool for SFTP,
    /// an `FTPFileSystem` (fresh login per operation) for FTP and FTPS.
    /// FTP reads `credentials` once, here; SFTP calls it on every connect.
    /// Close the result with `shutdown()` when it's no longer needed.
    public static func make(
        connection: ServerConnection,
        credentials: @escaping @Sendable () throws -> ResolvedCredentials,
        knownHosts: KnownHostStore = KnownHostStore(),
        onHealthChange: RemoteSessionPool.HealthHandler? = nil
    ) throws -> any ClosableRemoteFileSystem {
        switch connection.networkProtocol {
        case .sftp:
            return try makePool(connection: connection, credentials: credentials, knownHosts: knownHosts,
                                onHealthChange: onHealthChange)
        case .ftp, .ftps:
            return try FTPFileSystem(connection: connection, credentials: credentials())
        }
    }
}

/// A remote file system that may hold connections open.
public protocol ClosableRemoteFileSystem: RemoteFileSystem {
    /// Closes open connections; later calls may fail with `.cancelled`.
    func shutdown() async
}

extension RemoteSessionPool: ClosableRemoteFileSystem {}

/// A remote file system that stops signing in for a while after the server
/// rejects a login, because servers ban clients that keep retrying one.
public protocol SignInCooldownFileSystem: RemoteFileSystem {
    /// Called whenever the server itself rejects a login (not when the
    /// cooldown answers in its place), with the error and when it happened.
    func setSignInRejectionHandler(_ handler: (@Sendable (RemoteError, Date) -> Void)?) async
    /// Resumes a cooldown that began in an earlier process (the extension is
    /// relaunched often): sign-ins fail fast with `error` until the cooldown
    /// that started at `failedAt` ends. Does nothing for other errors, or if
    /// that cooldown is already over.
    func restoreSignInFailure(_ error: RemoteError, failedAt: Date) async
    /// Clears connect backoff and sign-in cooldown.
    func resetFailures() async
}

extension RemoteSessionPool: SignInCooldownFileSystem {}

extension FTPFileSystem: SignInCooldownFileSystem {}

extension RemoteSessionPool: TemporaryCleanupRetrying {}

extension FTPFileSystem: TemporaryCleanupRetrying {}

extension FTPFileSystem: ClosableRemoteFileSystem {
    /// Every operation logs in and out on its own; nothing stays open.
    public func shutdown() async {}
}
