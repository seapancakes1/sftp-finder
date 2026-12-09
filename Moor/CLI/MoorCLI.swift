import FileProvider
import CryptoKit
import Foundation
import MoorCore

/// Headless commands for scripts and the end-to-end harness:
///
///     Moor --cli list
///     Moor --cli add --nickname N --host H [--port P] --user U [--path /dir]
///                    [--protocol sftp|ftp|ftps] [--own-location]
///                    (--key-stdin | --password-stdin)
///     Moor --cli clone --id UUID [--nickname N] [--path /dir [--create-path]] [--own-location]
///     Moor --cli set-auth --id UUID (--key-stdin | --password-stdin)
///     Moor --cli remove --id UUID
///     Moor --cli status --id UUID
///     Moor --cli rescan --id UUID [--path /dir]
///     Moor --cli finder-path --id UUID [--path /dir]
///     Moor --cli migrate
///     Moor --cli ls|hash|rm|mkdir --id UUID --path /file-or-dir
///     Moor --cli put --id UUID --path /file --from LOCALFILE
///
/// `ls`, `hash`, `put`, `rm` and `mkdir` talk to the server directly (their
/// own sessions, not Finder's), so scripts can check Finder against the
/// server. `--path` is absolute on the server.
///
/// It runs as the app binary, so it has the app's Keychain group, App
/// Group and File Provider access. A key passed with `--key-stdin` is
/// stored in the Keychain; its passphrase, if any, is read from the
/// `MOOR_KEY_PASSPHRASE` environment variable.
@MainActor
enum MoorCLI {
    static func runAndExit(_ arguments: [String]) -> Never {
        Task { @MainActor in
            let code: Int32
            do {
                try await run(arguments)
                code = 0
            } catch let error as CLIError {
                FileHandle.standardError.write(Data("moor: \(error.message)\n".utf8))
                code = error.exitCode
            } catch {
                FileHandle.standardError.write(Data("moor: \(HumanErrorFormatter.describe(error))\n".utf8))
                code = 1
            }
            exit(code)
        }
        dispatchMain()
    }

    struct CLIError: Error {
        let message: String
        var exitCode: Int32 = 1
        static func usage(_ message: String) -> CLIError { CLIError(message: message, exitCode: 64) }
    }

    private static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first else { throw CLIError.usage(usage) }
        let options = try Options(Array(arguments.dropFirst()))
        switch command {
        case "list": try list()
        case "add": try await add(options)
        case "clone": try await clone(options)
        case "set-auth": try await setAuth(options)
        case "remove": try await remove(options)
        case "status": try status(options)
        case "rescan": try await rescan(options)
        case "finder-path": try await finderPath(options)
        case "evict": try await evict(options)
        case "lock-all": try await lockAll()
        case "migrate": try await migrate()
        case "ls", "hash", "put", "rm", "mkdir": try await serverCommand(command, options)
        case "help", "--help", "-h": print(usage)
        default: throw CLIError.usage("unknown command '\(command)'\n\(usage)")
        }
    }

    private static let usage = """
    usage: Moor --cli <command> [options]
      list
      add --nickname N --host H [--port P] --user U [--path DIR] [--protocol sftp|ftp|ftps]
          [--own-location] (--key-stdin | --password-stdin)
      clone --id UUID [--nickname N] [--path DIR [--create-path]] [--own-location]
      set-auth --id UUID (--key-stdin | --password-stdin)
      remove --id UUID
      status --id UUID
      rescan --id UUID [--path DIR]
      finder-path --id UUID [--path DIR]
      evict --local FINDERPATH   (drops the downloaded copy; for testing)
      lock-all                   (evicts every download in every Moor location, as quitting
                                  with background updates off does; for testing)
      migrate
      ls [--recursive] --id UUID --path SERVERPATH
      hash|rm|mkdir --id UUID --path SERVERPATH
      put --id UUID --path SERVERPATH --from LOCALFILE|-   (- reads stdin)
    """

    // MARK: - Commands

    private static func list() throws {
        let vault = CredentialVault()
        let rows = try ConnectionStore().load().map { connection -> [String: Any] in
            let auth: String
            switch connection.authentication {
            case .password: auth = "password"
            case .privateKey:
                // The sandboxed extension can only use a key stored in the
                // Keychain, not one it would have to read from disk.
                let stored = ((try? vault.privateKeyMaterial(for: connection.id)) ?? nil) != nil
                auth = stored ? "key" : "key (file only)"
            }
            return [
                "id": connection.id.uuidString,
                "auth": auth,
                "nickname": connection.nickname,
                "protocol": connection.networkProtocol.rawValue,
                "host": connection.host,
                "port": connection.port,
                "user": connection.username,
                "path": connection.defaultRemotePath ?? "",
                "finder": connection.finderPresentation.rawValue,
            ]
        }
        try printJSON(rows)
    }

    private static func add(_ options: Options) async throws {
        let nickname = try options.required("nickname")
        let host = try options.required("host")
        let user = try options.required("user")
        let proto: NetworkProtocol
        if let raw = options.value("protocol") {
            guard let parsed = NetworkProtocol(rawValue: raw) else {
                throw CLIError.usage("--protocol must be sftp, ftp or ftps")
            }
            proto = parsed
        } else {
            proto = .sftp
        }
        var port: Int?
        if let raw = options.value("port") {
            guard let parsed = Int(raw), (1...65_535).contains(parsed) else {
                throw CLIError.usage("--port must be 1-65535")
            }
            port = parsed
        }

        let id = UUID()
        let vault = CredentialVault()
        let authentication = try storeCredentials(options, protocol: proto, id: id, vault: vault)

        let connection = ServerConnection(
            id: id,
            nickname: nickname,
            networkProtocol: proto,
            host: host,
            port: port,
            username: user,
            authentication: authentication,
            defaultRemotePath: options.value("path"),
            finderPresentation: options.flag("own-location") ? .ownLocation : .umbrella
        )
        let manager = PersistentConnectionManager(store: try ConnectionStore(), vault: vault)
        do {
            try await manager.add(connection)
        } catch {
            try? vault.removeAll(for: id)
            throw error
        }
        SyncSharedState.bumpCredentialRevision(serverID: id)
        try await syncDomains()
        ConnectionChangeNotifier.post()
        print(id.uuidString)
    }

    /// Saves the key or password from stdin for `id` and returns the
    /// matching authentication method.
    private static func storeCredentials(
        _ options: Options,
        protocol proto: NetworkProtocol,
        id: UUID,
        vault: CredentialVault
    ) throws -> AuthenticationMethod {
        switch (options.flag("key-stdin"), options.flag("password-stdin")) {
        case (true, false):
            guard proto == .sftp else { throw CLIError.usage("key sign-in is only for SFTP") }
            let pem = readStandardInput()
            guard pem.contains("PRIVATE KEY") else {
                throw CLIError(message: "stdin did not contain a private key")
            }
            try vault.setPrivateKey(pem: pem, for: id)
            let passphrase = ProcessInfo.processInfo.environment["MOOR_KEY_PASSPHRASE"] ?? ""
            if !passphrase.isEmpty {
                try vault.setPassphrase(passphrase, for: id)
            }
            return .privateKey(
                path: storedKeyPlaceholder,
                passphraseKeychainReference: passphrase.isEmpty ? nil : id.uuidString
            )
        case (false, true):
            var password = readStandardInput()
            if password.hasSuffix("\n") { password.removeLast() }
            guard !password.isEmpty else { throw CLIError(message: "stdin did not contain a password") }
            try vault.setPassword(password, for: id)
            return .password(keychainReference: id.uuidString)
        default:
            throw CLIError.usage("pass exactly one of --key-stdin or --password-stdin")
        }
    }

    /// Replaces a connection's sign-in (password or key from stdin), like
    /// editing it in the app: the extension rebuilds its sessions.
    private static func setAuth(_ options: Options) async throws {
        let source = try lookup(options)
        let vault = CredentialVault()
        let authentication = try storeCredentials(options, protocol: source.networkProtocol, id: source.id, vault: vault)
        if case .password = authentication {
            try vault.removePrivateKey(for: source.id)
        }
        var updated = source
        updated.authentication = authentication
        try await PersistentConnectionManager(store: try ConnectionStore(), vault: vault).update(updated)
        SyncSharedState.bumpCredentialRevision(serverID: source.id)
        try await syncDomains()
        ConnectionChangeNotifier.post()
    }

    /// A copy of a saved connection (new id), with its secrets and trusted
    /// host key copied inside the app — for a scratch root on a real
    /// server without retyping or exposing credentials.
    private static func clone(_ options: Options) async throws {
        let source = try lookup(options)
        let id = UUID()
        let vault = CredentialVault()
        var authentication = source.authentication
        switch source.authentication {
        case .password:
            try vault.setPassword(try vault.password(for: source.id), for: id)
            authentication = .password(keychainReference: id.uuidString)
        case .privateKey(let path, let passphraseRef):
            guard let pem = try vault.privateKeyMaterial(for: source.id) else {
                throw CLIError(message: "this connection's key isn't saved in the Keychain yet; choose the key again in Moor first")
            }
            try vault.setPrivateKey(pem: pem, for: id)
            if passphraseRef != nil, let passphrase = try vault.passphrase(for: source.id) {
                try vault.setPassphrase(passphrase, for: id)
            }
            authentication = .privateKey(path: path, passphraseKeychainReference: passphraseRef == nil ? nil : id.uuidString)
        }
        let knownHosts = KnownHostStore()
        if let trusted = try knownHosts.host(for: source.id) {
            try knownHosts.trust(KnownHost(
                connectionID: id,
                fingerprintSHA256: trusted.fingerprintSHA256,
                algorithm: trusted.algorithm,
                host: trusted.host,
                port: trusted.port
            ))
        }
        let copy = ServerConnection(
            id: id,
            nickname: options.value("nickname") ?? "\(source.nickname) copy",
            networkProtocol: source.networkProtocol,
            host: source.host,
            port: source.port,
            username: source.username,
            authentication: authentication,
            defaultRemotePath: options.value("path") ?? source.defaultRemotePath,
            finderPresentation: options.flag("own-location") ? .ownLocation : .umbrella
        )
        do {
            if options.flag("create-path"), let path = copy.defaultRemotePath {
                try await createDirectory(path, on: copy)
            }
            try await PersistentConnectionManager(store: try ConnectionStore(), vault: vault).add(copy)
        } catch {
            try? vault.removeAll(for: id)
            try? knownHosts.forget(connectionID: id)
            throw error
        }
        SyncSharedState.bumpCredentialRevision(serverID: id)
        try await syncDomains()
        ConnectionChangeNotifier.post()
        print(id.uuidString)
    }

    private static func serverCommand(_ command: String, _ options: Options) async throws {
        let connection = try lookup(options)
        let path = RemotePath.normalizeUserInput(try options.required("path"))
        let vault = CredentialVault()
        let fileSystem = try RemoteFileSystems.make(connection: connection, credentials: { try vault.resolve(for: connection) })
        do {
            switch command {
            case "ls":
                let item = try await fileSystem.stat(path)
                var rows: [[String: Any]] = []
                var pending: [(String, String)] = item.kind == .directory ? [(path, "")] : []
                if item.kind != .directory { rows.append(row(item, relative: item.name)) }
                while let (directory, prefix) = pending.popLast() {
                    for child in try await fileSystem.list(directory) {
                        let relative = prefix.isEmpty ? child.name : "\(prefix)/\(child.name)"
                        rows.append(row(child, relative: relative))
                        if options.flag("recursive"), child.kind == .directory {
                            pending.append((child.path, relative))
                        }
                    }
                }
                try printJSON(rows.sorted { ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") })
            case "hash":
                let local = FileManager.default.temporaryDirectory.appendingPathComponent("moor-cli-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: local) }
                _ = try await fileSystem.download(path, to: local, progress: nil)
                print(try sha256Hex(of: local))
            case "put":
                let source = try options.required("from")
                if source == "-" {
                    // The CLI is sandboxed like the app, so it can't open
                    // most paths a script passes; stdin always works.
                    let staged = FileManager.default.temporaryDirectory
                        .appendingPathComponent("moor-put-\(UUID().uuidString)")
                    let data = try FileHandle.standardInput.readToEnd() ?? Data()
                    try data.write(to: staged)
                    defer { try? FileManager.default.removeItem(at: staged) }
                    _ = try await fileSystem.upload(from: staged, to: path, progress: nil)
                } else {
                    _ = try await fileSystem.upload(from: URL(fileURLWithPath: source), to: path, progress: nil)
                }
            case "rm":
                if try await fileSystem.stat(path).kind == .directory {
                    try await fileSystem.removeRecursively(path)
                } else {
                    try await fileSystem.removeFile(path)
                }
            case "mkdir":
                try await createDirectories(path, in: fileSystem)
            default:
                break
            }
        } catch {
            await fileSystem.shutdown()
            throw error
        }
        await fileSystem.shutdown()
    }

    private static func row(_ item: RemoteItem, relative: String) -> [String: Any] {
        [
            "path": relative,
            "name": item.name,
            "kind": String(describing: item.kind),
            "size": item.size,
            "mtime": item.modifiedAt?.timeIntervalSince1970 ?? 0,
        ]
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `mkdir -p`: creates each missing folder along `path`.
    private static func createDirectories(_ path: String, in fileSystem: any RemoteFileSystem) async throws {
        var current = RemotePath.rootPath
        for component in path.split(separator: "/") {
            current = RemotePath.appending(String(component), to: current)
            do {
                _ = try await fileSystem.createDirectory(current)
            } catch RemoteError.alreadyExists {
                guard try await fileSystem.stat(current).kind == .directory else {
                    throw CLIError(message: "\(current) exists on the server and isn't a folder")
                }
            }
        }
    }

    /// Creates `path` and any missing parents on the server.
    private static func createDirectory(_ path: String, on connection: ServerConnection) async throws {
        let vault = CredentialVault()
        let fileSystem = try RemoteFileSystems.make(connection: connection, credentials: { try vault.resolve(for: connection) })
        do {
            try await createDirectories(RemotePath.normalizeUserInput(path), in: fileSystem)
        } catch {
            await fileSystem.shutdown()
            throw error
        }
        await fileSystem.shutdown()
    }

    private static func remove(_ options: Options) async throws {
        let connection = try lookup(options)
        let manager = PersistentConnectionManager(store: try ConnectionStore())
        try await manager.remove(id: connection.id)
        PluginStateStore().clearAll(connectionID: connection.id)
        ProtectedPathRegistry().clear(connectionID: connection.id)
        SyncFailureStore().clearAll(connectionID: connection.id)
        let domains = DomainManager()
        await domains.evictRemovedServer(connectionID: connection.id)
        try await syncDomains()
        ConnectionChangeNotifier.post()
    }

    private static func status(_ options: Options) throws {
        let connection = try lookup(options)
        guard let status = SyncSharedState.status(for: connection.id) else {
            try printJSON(["health": "unknown"])
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(status)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func rescan(_ options: Options) async throws {
        let connection = try lookup(options)
        let domains = DomainManager()
        if let path = options.value("path") {
            await domains.signalPathRefresh(connectionID: connection.id, path: path)
        } else {
            await domains.signalServerRefresh(for: connection.id)
        }
    }

    private static func finderPath(_ options: Options) async throws {
        let connection = try lookup(options)
        let domains = DomainManager()
        let url: URL?
        if let path = options.value("path") {
            url = try await domains.userVisibleURL(connectionID: connection.id, path: path)
        } else {
            url = try await domains.userVisibleURL(for: connection.id)
        }
        guard let url else { throw CLIError(message: "Finder has not created this server's folder yet", exitCode: 2) }
        print(url.path)
    }

    /// Asks the system to drop the downloaded copy of an item in a Moor
    /// location (a folder recursively). Items with changes not yet uploaded
    /// are kept.
    private static func evict(_ options: Options) async throws {
        guard let path = options.value("local") else { throw CLIError.usage("evict needs --local FINDERPATH") }
        let url = URL(fileURLWithPath: path)
        let (identifier, domainID): (NSFileProviderItemIdentifier, NSFileProviderDomainIdentifier) =
            try await withCheckedThrowingContinuation { continuation in
                NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { identifier, domainID, error in
                    if let identifier, let domainID {
                        continuation.resume(returning: (identifier, domainID))
                    } else {
                        continuation.resume(throwing: error ?? CLIError(message: "\(path) isn't in a Moor location", exitCode: 2))
                    }
                }
            }
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier == domainID }),
              let manager = NSFileProviderManager(for: domain) else {
            throw CLIError(message: "\(path) isn't in a Moor location", exitCode: 2)
        }
        try await manager.evictItem(identifier: identifier)
        print("evicted \(identifier.rawValue)")
    }

    private static func lockAll() async throws {
        let domains = try await DomainManager().domains()
        let complete = await FinderEvictor().evictEverything(in: domains, deadline: Date().addingTimeInterval(60))
        print(complete ? "locked \(domains.count) location(s)" : "locked \(domains.count) location(s); some items were kept (not uploaded, open, or slow)")
        if !complete { throw CLIError(message: "not everything could be evicted", exitCode: 3) }
    }

    private static func migrate() async throws {
        let domains = DomainManager()
        await domains.migrateIfNeeded()
        try await domains.ensureMoorDomainRegistered()
        await domains.signalMoorRootRefresh()
        for url in DomainManager.preservedDataURLs {
            print(url.path)
        }
    }

    // MARK: - Helpers

    /// Key-based connections keep the key in the Keychain; the path is
    /// only a fallback for connections saved before that.
    private static let storedKeyPlaceholder = URL(fileURLWithPath: "/dev/null")

    private static func syncDomains() async throws {
        let domains = DomainManager()
        await domains.migrateIfNeeded()
        try await domains.syncDomains(connections: try ConnectionStore().load())
        await domains.signalMoorRootRefresh()
    }

    private static func lookup(_ options: Options) throws -> ServerConnection {
        let raw = try options.required("id")
        guard let id = UUID(uuidString: raw) else { throw CLIError.usage("--id must be a UUID") }
        guard let connection = try ConnectionStore().load().first(where: { $0.id == id }) else {
            throw CLIError(message: "no connection with id \(raw)", exitCode: 3)
        }
        return connection
    }

    private static func readStandardInput() -> String {
        String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    }

    private static func printJSON(_ value: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    /// `--name value` options and bare `--flag`s.
    struct Options {
        private var values: [String: String] = [:]
        private var flags: Set<String> = []
        private static let flagNames: Set<String> = ["key-stdin", "password-stdin", "own-location", "create-path", "recursive"]

        init(_ arguments: [String]) throws {
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                guard argument.hasPrefix("--") else {
                    throw CLIError.usage("unexpected argument '\(argument)'")
                }
                let name = String(argument.dropFirst(2))
                if Self.flagNames.contains(name) {
                    flags.insert(name)
                    index += 1
                    continue
                }
                guard index + 1 < arguments.count else {
                    throw CLIError.usage("--\(name) needs a value")
                }
                values[name] = arguments[index + 1]
                index += 2
            }
        }

        func value(_ name: String) -> String? { values[name] }
        func flag(_ name: String) -> Bool { flags.contains(name) }
        func required(_ name: String) throws -> String {
            guard let value = values[name], !value.isEmpty else {
                throw CLIError.usage("--\(name) is required")
            }
            return value
        }
    }
}
