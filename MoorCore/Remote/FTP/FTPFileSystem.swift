import Foundation

/// FTP / FTPS implementation of `RemoteFileSystem` on top of libcurl.
///
/// Design:
/// - One libcurl easy handle per operation, each on its own thread
///   (`CurlOperation`). No session reuse: FTP login is cheap next to the
///   correctness cost of a shared stateful control connection, and it keeps
///   every operation independent of earlier failures.
/// - At most `maxConcurrentOperations` operations per server run at once.
///   Servers commonly cap connections per IP; excess callers wait (FIFO) and
///   leave the queue immediately when cancelled.
/// - Paths: `/` is the login directory (see `FTPPathEncoding`).
/// - Listings prefer MLSD (RFC 3659). A server that rejects MLSD/MLST with
///   500/501/502/504 is remembered and served with LIST + `FTPListParser`.
public actor FTPFileSystem: RemoteFileSystem {
    public static let maxConcurrentOperations = 2

    private let config: FTPConnectionConfig
    private let gate = AsyncSemaphore(value: FTPFileSystem.maxConcurrentOperations)
    /// nil = not tried yet, true/false = learned from the server.
    private var mlsdSupported: Bool?
    private var mlstSupported: Bool?

    /// Cap on symlinks resolved (one MLST each) per directory listing.
    private static let maxSymlinkResolutions = 16

    /// After the server rejects the login, operations fail with that error
    /// without connecting until this passes: every FTP operation is a new
    /// login, and servers ban clients that keep retrying a bad one.
    public static let signInCooldown: TimeInterval = 300
    private var signInFailure: (error: RemoteError, until: Date)?
    private var signInRejectionHandler: (@Sendable (RemoteError, Date) -> Void)?
    private var pendingCleanups: [PendingTemporaryCleanup] = []
    private var cleanupHandler: (@Sendable ([PendingTemporaryCleanup]) -> Void)?
    private var drainingCleanups = false
    private let now: @Sendable () -> Date

    public init(
        host: String, port: Int = 21, username: String, password: String, tls: FTPTLSMode = .none,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = FTPConnectionConfig(host: host, port: port, username: username, password: password, tls: tls)
        self.now = now
    }

    // MARK: - RemoteFileSystem

    public func list(_ path: String) async throws -> [RemoteItem] {
        let p = try normalized(path)
        return try await listEntries(p, resolveLinks: true).map(\.item)
    }

    public func stat(_ path: String) async throws -> RemoteItem {
        let p = try normalized(path)
        if p == RemotePath.rootPath { return Self.rootItem }
        if let item = try await mlst(p) { return item }

        // No MLST: find the name in the parent's listing.
        let parent = RemotePath.parent(of: p)
        let name = RemotePath.filename(of: p)
        let entries: [ListedEntry]
        do {
            entries = try await listEntries(parent, resolveLinks: false)
        } catch RemoteError.notFound, RemoteError.wrongKind {
            throw RemoteError.notFound(path: p)
        }
        guard let match = entries.first(where: { $0.item.name == name }) else {
            throw RemoteError.notFound(path: p)
        }
        return match.item
    }

    @discardableResult
    public func download(_ path: String, to localURL: URL, progress: TransferProgress?) async throws -> RemoteItem {
        let p = try normalized(path)
        let item = try await stat(p)
        if item.kind == .directory { throw RemoteError.wrongKind(path: p) }

        let fm = FileManager.default
        guard fm.createFile(atPath: localURL.path, contents: nil) else {
            throw RemoteError.other("Could not create local file \(localURL.lastPathComponent)")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: localURL)
        } catch {
            throw RemoteError.other("Could not open local file \(localURL.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        do {
            _ = try await execute(
                CurlRequest(url: fileURL(p), body: .download(handle), deadline: .transfer),
                path: p, intent: .read, operation: "download", progress: progress)
        } catch RemoteError.notFound(let missing) {
            try? handle.close()
            try? fm.removeItem(at: localURL)
            // RETR answers 550 for "not readable" too. The file was just
            // stat'ed, so if it's still there, say so: "not found" would make
            // Finder delete it, and the next scan would bring it back.
            if (try? await existing(p)) != nil { throw RemoteError.permissionDenied(path: p) }
            throw RemoteError.notFound(path: missing)
        } catch {
            try? handle.close()
            try? fm.removeItem(at: localURL)
            throw error
        }
        return item
    }

    @discardableResult
    public func upload(from localURL: URL, to path: String, progress: TransferProgress?) async throws -> RemoteItem {
        let p = try normalized(path)
        if p == RemotePath.rootPath { throw RemoteError.wrongKind(path: p) }
        let destination = await writeDestination(p)
        let parent = RemotePath.parent(of: destination)
        let tempPath = RemotePath.appending(RemoteTempNaming.temporaryName(for: RemotePath.filename(of: destination)), to: parent)
        guard FTPPathEncoding.isSendable(tempPath) else { throw RemoteError.other("Path contains control characters") }

        let handle: FileHandle
        let size: Int64
        do {
            handle = try FileHandle(forReadingFrom: localURL)
            let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
            size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            throw RemoteError.other("Could not read local file \(localURL.lastPathComponent): \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        let failure: Error
        var uploaded = false
        do {
            do {
                _ = try await exec(
                    CurlRequest(url: fileURL(tempPath), body: .upload(handle, size: size), deadline: .transfer),
                    progress: progress)
            } catch let f as CurlFailure {
                // A failing CWD means the parent directory is missing.
                if f.code == CurlCode.remoteAccessDenied || f.code == CurlCode.remoteFileNotFound {
                    throw RemoteError.notFound(path: parent)
                }
                throw translate(f, path: p, intent: .write, operation: "upload")
            }
            uploaded = true
            try await moveOver(tempPath, to: destination)
            if destination == p { return try await stat(p) }
            // Report the file under the name it was saved as; without MLST
            // a stat of the link itself would only say "symlink".
            let saved = try await stat(destination)
            return RemoteItem(path: p, name: RemotePath.filename(of: p), kind: saved.kind, size: saved.size,
                              modifiedAt: saved.modifiedAt, permissions: saved.permissions)
        } catch {
            failure = error
        }
        // Cleanup must run even when the caller was cancelled, so it goes
        // through a detached task, which doesn't inherit cancellation. A
        // complete upload whose target is missing (a replace that couldn't
        // put the old file back) is the only copy of the new content: keep it.
        let cleanup = PendingTemporaryCleanup(path: tempPath, target: destination, completeSize: uploaded ? 0 : nil, since: now())
        await Task.detached { [self] in
            await cleanUp(cleanup)
        }.value
        throw failure
    }

    @discardableResult
    public func createDirectory(_ path: String) async throws -> RemoteItem {
        let p = try normalized(path)
        if p == RemotePath.rootPath { throw RemoteError.alreadyExists(path: p) }
        do {
            _ = try await exec(command(["MKD \(FTPPathEncoding.commandArgument(p))"]))
        } catch let f as CurlFailure {
            guard isPathRejection(f) else { throw translate(f, path: p, intent: .write, operation: "create folder") }
            if try await existing(p) != nil { throw RemoteError.alreadyExists(path: p) }
            if try await existing(RemotePath.parent(of: p)) == nil { throw RemoteError.notFound(path: p) }
            throw translate(f, path: p, intent: .write, operation: "create folder")
        }
        return try await stat(p)
    }

    public func removeFile(_ path: String) async throws {
        let p = try normalized(path)
        if p == RemotePath.rootPath { throw RemoteError.wrongKind(path: p) }
        do {
            _ = try await exec(command(["DELE \(FTPPathEncoding.commandArgument(p))"]))
        } catch let f as CurlFailure {
            guard isPathRejection(f) else { throw translate(f, path: p, intent: .write, operation: "remove file") }
            guard let item = try await existing(p) else { throw RemoteError.notFound(path: p) }
            if item.kind == .directory { throw RemoteError.wrongKind(path: p) }
            throw translate(f, path: p, intent: .write, operation: "remove file")
        }
    }

    public func removeDirectory(_ path: String) async throws {
        let p = try normalized(path)
        if p == RemotePath.rootPath { throw RemoteError.permissionDenied(path: p) }
        do {
            _ = try await exec(command(["RMD \(FTPPathEncoding.commandArgument(p))"]))
        } catch let f as CurlFailure {
            guard isPathRejection(f) else { throw translate(f, path: p, intent: .write, operation: "remove folder") }
            guard let item = try await existing(p) else { throw RemoteError.notFound(path: p) }
            if item.kind != .directory { throw RemoteError.wrongKind(path: p) }
            // 550 and 553 are both used for "directory not empty"; look.
            if !(try await listEntries(p, resolveLinks: false)).isEmpty { throw RemoteError.notEmpty(path: p) }
            throw translate(f, path: p, intent: .write, operation: "remove folder")
        }
    }

    public func removeRecursively(_ path: String) async throws {
        let p = try normalized(path)
        if p == RemotePath.rootPath { throw RemoteError.other("Refusing to remove the server root") }
        let item: RemoteItem
        do { item = try await stat(p) } catch RemoteError.notFound { return }

        // stat follows links: a link to a folder looks like the folder.
        // Remove the link itself, never what it points to.
        let removeAsFile: Bool
        if item.kind != .directory {
            removeAsFile = true
        } else {
            removeAsFile = try await isSymlink(p)
        }
        if removeAsFile {
            do { try await removeFile(p) } catch RemoteError.notFound {}
            return
        }
        try await removeTree(p)
    }

    private func removeTree(_ p: String) async throws {
        let children: [ListedEntry]
        do { children = try await listEntries(p, resolveLinks: true) } catch RemoteError.notFound { return }
        let links = await symlinkNamesFromLIST(p) ?? []
        for child in children {
            try Task.checkCancellation()
            let childPath = child.item.path
            if child.item.kind == .directory && !child.isLink && !links.contains(child.item.name) {
                try await removeTree(childPath)
            } else {
                // Links are removed, never followed into their target.
                do { try await removeFile(childPath) } catch RemoteError.notFound {}
            }
        }
        do { try await removeDirectory(p) } catch RemoteError.notFound {}
    }

    /// Whether `p` itself is a symlink, from its parent's listings.
    private func isSymlink(_ p: String) async throws -> Bool {
        let parent = RemotePath.parent(of: p)
        let name = RemotePath.filename(of: p)
        if let names = await symlinkNamesFromLIST(parent), names.contains(name) { return true }
        let siblings = try await listEntries(parent, resolveLinks: false)
        return siblings.first { $0.item.name == name }?.isLink ?? false
    }

    /// Names of the symlinks in `p` according to LIST, whose `ls -l` style
    /// lines start with "l". Some servers give a link its target's type in
    /// MLSD (ProFTPD without `FactsOptions UseSlink`, as far as we know), so
    /// recursive deletes ask here too before descending. Nil if LIST fails
    /// or isn't Unix-style.
    private func symlinkNamesFromLIST(_ p: String) async -> Set<String>? {
        guard let out = try? await exec(CurlRequest(url: dirURL(p), body: .collect, deadline: .transfer)) else { return nil }
        let text = String(decoding: out.body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return Set(Self.parseLIST(text, parent: p).filter(\.isLink).map(\.item.name))
    }

    public func rename(_ oldPath: String, to newPath: String) async throws {
        let from = try normalized(oldPath)
        let to = try normalized(newPath)
        if from == RemotePath.rootPath || to == RemotePath.rootPath { throw RemoteError.permissionDenied(path: RemotePath.rootPath) }
        // FTP has no atomic no-overwrite rename, so this check is racy; the
        // sync engine never renames onto a path it hasn't just seen vacant.
        // TODO: case-only renames on case-insensitive servers report .alreadyExists.
        if try await existing(to) != nil { throw RemoteError.alreadyExists(path: to) }
        guard try await existing(from) != nil else { throw RemoteError.notFound(path: from) }
        do {
            _ = try await exec(command(renameCommands(from, to)))
        } catch let f as CurlFailure {
            guard isPathRejection(f) else { throw translate(f, path: from, intent: .write, operation: "rename") }
            if try await existing(from) == nil { throw RemoteError.notFound(path: from) }
            if try await existing(to) != nil { throw RemoteError.alreadyExists(path: to) }
            if try await existing(RemotePath.parent(of: to)) == nil { throw RemoteError.notFound(path: to) }
            throw translate(f, path: from, intent: .write, operation: "rename")
        }
    }

    // MARK: - Listing

    private struct ListedEntry {
        var item: RemoteItem
        /// The server reported a link (the item may carry the target's kind).
        var isLink: Bool
    }

    private static let rootItem = RemoteItem(
        path: RemotePath.rootPath, name: RemotePath.rootPath, kind: .directory, size: 0, modifiedAt: nil, permissions: nil)

    private func listEntries(_ p: String, resolveLinks: Bool) async throws -> [ListedEntry] {
        if mlsdSupported != false {
            do {
                let out = try await exec(CurlRequest(
                    url: dirURL(p), customRequest: "MLSD", body: .collect, deadline: .transfer))
                mlsdSupported = true
                let parsed = FTPMachineListing.parse(String(decoding: out.body, as: UTF8.self))
                var entries = parsed.compactMap { entry -> ListedEntry? in
                    guard isAddressable(entry.name) else { return nil }
                    let item = RemoteItem(
                        path: RemotePath.appending(entry.name, to: p), name: entry.name, kind: entry.kind,
                        size: entry.size, modifiedAt: entry.modifiedAt, permissions: entry.permissions)
                    return ListedEntry(item: item, isLink: entry.isSymlink)
                }
                if resolveLinks { await resolveSymlinks(&entries) }
                return entries
            } catch let f as CurlFailure {
                if FTPErrorClassifier.isUnsupportedCommand(f) {
                    mlsdSupported = false
                } else {
                    throw await listFailure(f, p)
                }
            }
        }

        let out: CurlOutput
        do {
            out = try await exec(CurlRequest(url: dirURL(p), body: .collect, deadline: .transfer))
        } catch let f as CurlFailure {
            throw await listFailure(f, p)
        }
        // FTPListParser splits on "\n"/"\r" Characters, and Swift treats "\r\n" as
        // one Character, so normalize line endings first.
        let text = String(decoding: out.body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return Self.parseLIST(text, parent: p).filter { isAddressable($0.item.name) }
    }

    /// LIST output through the v1 parser. Symlinks stay `.symlink`: without
    /// MLST there is no cheap way to learn the target's kind.
    // TODO: resolve LIST symlinks (e.g. probe with CWD) if real servers need it.
    private static func parseLIST(_ text: String, parent: String) -> [ListedEntry] {
        var linkNames = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) where line.first == "l" {
            if let file = FTPListParser.parseLine(String(line), parentPath: parent) { linkNames.insert(file.name) }
        }
        return FTPListParser.parseUnixListing(text, parentPath: parent).map { file in
            let isLink = linkNames.contains(file.name)
            let kind: RemoteItemKind = file.isDirectory ? .directory : (isLink ? .symlink : .file)
            let item = RemoteItem(
                path: RemotePath.appending(file.name, to: parent), name: file.name, kind: kind, size: file.size,
                modifiedAt: file.modifiedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) },
                permissions: file.permissions)
            return ListedEntry(item: item, isLink: isLink)
        }
    }

    private func isAddressable(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
    }

    private func resolveSymlinks(_ entries: inout [ListedEntry]) async {
        var budget = Self.maxSymlinkResolutions
        for index in entries.indices where entries[index].isLink {
            guard budget > 0 else { break }
            budget -= 1
            guard let target = try? await mlst(entries[index].item.path), target.kind != .symlink else { continue }
            entries[index].item = RemoteItem(
                path: entries[index].item.path, name: entries[index].item.name, kind: target.kind,
                size: target.size, modifiedAt: target.modifiedAt, permissions: target.permissions)
        }
    }

    /// A failed listing's CWD or command rejection: missing, not a folder, or
    /// forbidden. Look at what is there to tell them apart.
    private func listFailure(_ f: CurlFailure, _ p: String) async -> RemoteError {
        if f.code == CurlCode.remoteAccessDenied || f.code == CurlCode.remoteFileNotFound || isPathRejection(f) {
            do {
                let item = try await stat(p)
                return item.kind == .directory ? .permissionDenied(path: p) : .wrongKind(path: p)
            } catch RemoteError.notFound {
                return .notFound(path: p)
            } catch let error as RemoteError {
                return error
            } catch {
                return .other(error.localizedDescription)
            }
        }
        return translate(f, path: p, intent: .read, operation: "list")
    }

    /// MLST for one path. nil when the server doesn't support it (or its
    /// reply could not be read); throws `.notFound` for a missing path.
    private func mlst(_ p: String) async throws -> RemoteItem? {
        guard mlstSupported != false else { return nil }
        let out: CurlOutput
        do {
            out = try await exec(command(["MLST \(FTPPathEncoding.commandArgument(p))"]))
        } catch let f as CurlFailure {
            if FTPErrorClassifier.isUnsupportedCommand(f) {
                mlstSupported = false
                return nil
            }
            if CurlCode.replyErrors.contains(f.code) && (f.responseCode == 550 || f.responseCode == 450) {
                throw RemoteError.notFound(path: p)
            }
            throw translate(f, path: p, intent: .read, operation: "stat")
        }
        guard let entry = FTPMachineListing.parseMLSTReply(out.controlLines) else {
            // The reply carried no fact line we could see; don't keep paying
            // a wasted round trip on every stat.
            mlstSupported = false
            return nil
        }
        mlstSupported = true
        return RemoteItem(
            path: p, name: RemotePath.filename(of: p), kind: entry.kind, size: entry.size,
            modifiedAt: entry.modifiedAt, permissions: entry.permissions)
    }

    /// `stat` that maps `.notFound` to nil.
    private func existing(_ p: String) async throws -> RemoteItem? {
        do { return try await stat(p) } catch RemoteError.notFound { return nil }
    }

    // MARK: - Upload helpers

    private static let maxLinkHops = 8

    /// Where an upload to `p` lands. Saving over a symlink changes the file
    /// it points to (as on SFTP, and as an editor saving in place would),
    /// instead of replacing the link with a plain file. `p` itself when it
    /// is missing or not a link, and when the link's target isn't a file
    /// this login can see: dangling, a folder, a loop, or an absolute target
    /// outside a chrooted server's view. Then the link is replaced as before.
    private func writeDestination(_ p: String) async -> String {
        if mlstSupported != false {
            // A cheap check that spares new files a listing of their folder.
            do { _ = try await mlst(p) } catch { return p }
        }
        var current = p
        var resolvedEveryLink = false
        for _ in 0..<Self.maxLinkHops {
            guard let target = await symlinkTarget(current) else {
                resolvedEveryLink = true
                break
            }
            let next = RemotePath.resolve(target, against: RemotePath.parent(of: current))
            guard next != current, next != RemotePath.rootPath, FTPPathEncoding.isSendable(next) else { return p }
            current = next
        }
        guard resolvedEveryLink, current != p,
              let item = try? await existing(current), item.kind == .file else { return p }
        return current
    }

    /// The target of `p` if LIST shows it as a symlink. MLST could say so
    /// too ("type=OS.unix=slink:<target>"), but several servers give a link
    /// its target's facts there, while every Unix-style LIST marks links.
    private func symlinkTarget(_ p: String) async -> String? {
        let parent = RemotePath.parent(of: p)
        let name = RemotePath.filename(of: p)
        guard let out = try? await exec(CurlRequest(url: dirURL(parent), body: .collect, deadline: .transfer)) else {
            return nil
        }
        let text = String(decoding: out.body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        for line in text.split(whereSeparator: \.isNewline) {
            if let link = FTPListParser.symlink(inLine: String(line)), link.name == name { return link.target }
        }
        return nil
    }

    private func renameCommands(_ from: String, _ to: String) -> [String] {
        ["RNFR \(FTPPathEncoding.commandArgument(from))", "RNTO \(FTPPathEncoding.commandArgument(to))"]
    }

    /// RNFR/RNTO `from` onto `to`. If the server refuses because `to`
    /// exists, deletes `to` and tries once more (FTP has no atomic replace).
    private func moveOver(_ from: String, to: String) async throws {
        let refusal: CurlFailure
        do {
            _ = try await exec(command(renameCommands(from, to)))
            return
        } catch let f as CurlFailure {
            guard isPathRejection(f) else { throw translate(f, path: to, intent: .write, operation: "upload") }
            // A stat that finds nothing doesn't settle it: MLST follows
            // links, so a dangling link looks missing yet blocks the rename.
            if let target = try await existing(to), target.kind == .directory { throw RemoteError.wrongKind(path: to) }
            refusal = f
        }
        // Replace without ever deleting the old file before the new one is
        // in place: rename it aside, rename the new one in, then delete the
        // old one. If the second rename fails, put the old file back.
        let aside = RemotePath.appending(
            RemoteTempNaming.temporaryName(for: RemotePath.filename(of: to)),
            to: RemotePath.parent(of: to))
        do {
            _ = try await exec(command(renameCommands(to, aside)))
        } catch is CurlFailure {
            // Nothing there to move aside: the first refusal was the reason.
            throw translate(refusal, path: to, intent: .write, operation: "upload")
        }
        do {
            _ = try await exec(command(renameCommands(from, to)))
        } catch {
            _ = try? await exec(command(renameCommands(aside, to)))
            if let f = error as? CurlFailure { throw translate(f, path: to, intent: .write, operation: "upload") }
            throw error
        }
        // The old copy, set aside: kept only if the new one has vanished.
        await cleanUp(PendingTemporaryCleanup(path: aside, target: to, completeSize: 0, since: now()))
    }

    // MARK: - Temporary cleanup

    /// Removes a temporary now, or keeps it for after the server answers
    /// again (`TemporaryCleanupRetrying`).
    private func cleanUp(_ cleanup: PendingTemporaryCleanup) async {
        let outcome = await TemporaryCleanup.run(
            cleanup, stat: { try await self.stat($0) }, remove: { try await self.removeFile($0) })
        if outcome == .retryLater { addPendingCleanups([cleanup]) }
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

    /// Runs after an operation succeeds, so it never logs in just to clean up.
    private func drainCleanups() {
        guard !drainingCleanups, !pendingCleanups.isEmpty else { return }
        drainingCleanups = true
        let queue = pendingCleanups
        Task.detached { [self] in
            for cleanup in queue {
                let outcome = await TemporaryCleanup.run(
                    cleanup, stat: { try await self.stat($0) }, remove: { try await self.removeFile($0) })
                guard outcome == .done else { break }
                await finishCleanup(cleanup.path)
            }
            await endDrain()
        }
    }

    private func endDrain() {
        drainingCleanups = false
    }

    // MARK: - Plumbing

    private func normalized(_ path: String) throws -> String {
        let p = RemotePath.normalize(path)
        guard FTPPathEncoding.isSendable(p) else {
            throw RemoteError.other("Path contains control characters: \(path.debugDescription)")
        }
        return p
    }

    private func fileURL(_ p: String) -> String {
        FTPPathEncoding.url(scheme: config.scheme, host: config.host, path: p)
    }

    private func dirURL(_ p: String) -> String {
        FTPPathEncoding.url(scheme: config.scheme, host: config.host, path: p, directory: true)
    }

    /// A control-only request: log in, send the commands, no data transfer.
    private func command(_ commands: [String]) -> CurlRequest {
        CurlRequest(url: dirURL(RemotePath.rootPath), quote: commands, nobody: true, body: .none, deadline: .metadata)
    }

    /// True when the server answered a command with a path-level refusal
    /// (as opposed to a session failure).
    private func isPathRejection(_ f: CurlFailure) -> Bool {
        CurlCode.replyErrors.contains(f.code) && [450, 550, 551, 553].contains(f.responseCode)
    }

    /// Runs one operation under the per-server concurrency cap. Throws
    /// `CurlFailure` or `RemoteError.cancelled`.
    private func exec(_ request: CurlRequest, progress: TransferProgress? = nil) async throws -> CurlOutput {
        if let blocked = signInFailure {
            let remaining = blocked.until.timeIntervalSince(now())
            // More than the cooldown left means the clock went backwards.
            if remaining > 0, remaining <= Self.signInCooldown { throw blocked.error }
            signInFailure = nil
        }
        do {
            try await gate.acquire()
        } catch {
            throw RemoteError.cancelled
        }
        let result: Result<CurlOutput, Error>
        do {
            result = .success(try await CurlOperation.run(config: config, request: request, progress: progress))
        } catch {
            result = .failure(error)
        }
        await gate.release()
        if case .success = result { drainCleanups() }
        if case .failure(let failure as CurlFailure) = result,
           case .authenticationFailed = FTPErrorClassifier.classify(failure, path: RemotePath.rootPath, intent: .read, operation: "login") {
            let time = now()
            let error = RemoteError.authenticationFailed(failure.message)
            signInFailure = (error, time.addingTimeInterval(Self.signInCooldown))
            signInRejectionHandler?(error, time)
        }
        return try result.get()
    }

    /// See `SignInCooldownFileSystem.setSignInRejectionHandler`.
    public func setSignInRejectionHandler(_ handler: (@Sendable (RemoteError, Date) -> Void)?) {
        signInRejectionHandler = handler
    }

    /// See `SignInCooldownFileSystem.restoreSignInFailure`.
    public func restoreSignInFailure(_ error: RemoteError, failedAt: Date) {
        guard case .authenticationFailed = error else { return }
        let until = failedAt.addingTimeInterval(Self.signInCooldown)
        let remaining = until.timeIntervalSince(now())
        guard remaining > 0, remaining <= Self.signInCooldown else { return }
        signInFailure = (error, until)
    }

    /// Ends the sign-in cooldown, e.g. after the user changes the password.
    public func resetFailures() {
        signInFailure = nil
    }

    /// `exec` with failures translated to `RemoteError`.
    private func execute(
        _ request: CurlRequest, path: String, intent: FTPErrorClassifier.Intent, operation: String,
        progress: TransferProgress? = nil
    ) async throws -> CurlOutput {
        do {
            return try await exec(request, progress: progress)
        } catch let f as CurlFailure {
            throw translate(f, path: path, intent: intent, operation: operation)
        }
    }

    private func translate(
        _ f: CurlFailure, path: String, intent: FTPErrorClassifier.Intent, operation: String
    ) -> RemoteError {
        FTPErrorClassifier.classify(f, path: path, intent: intent, operation: operation)
    }
}
