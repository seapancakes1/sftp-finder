import Foundation
import MoorCore

/// Headless commands for scripts and the end-to-end harness:
///
///     Moor --cli list
///     Moor --cli add --nickname N --host H [--port P] --user U [--path /dir]
///                    [--protocol sftp|ftp|ftps] [--own-location]
///                    (--key-stdin | --password-stdin)
///     Moor --cli remove --id UUID
///     Moor --cli status --id UUID
///     Moor --cli rescan --id UUID [--path /dir]
///     Moor --cli finder-path --id UUID [--path /dir]
///     Moor --cli migrate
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
        case "remove": try await remove(options)
        case "status": try status(options)
        case "rescan": try await rescan(options)
        case "finder-path": try await finderPath(options)
        case "migrate": try await migrate()
        case "help", "--help", "-h": print(usage)
        default: throw CLIError.usage("unknown command '\(command)'\n\(usage)")
        }
    }

    private static let usage = """
    usage: Moor --cli <command> [options]
      list
      add --nickname N --host H [--port P] --user U [--path DIR] [--protocol sftp|ftp|ftps]
          [--own-location] (--key-stdin | --password-stdin)
      remove --id UUID
      status --id UUID
      rescan --id UUID [--path DIR]
      finder-path --id UUID [--path DIR]
      migrate
    """

    // MARK: - Commands

    private static func list() throws {
        let rows = try ConnectionStore().load().map { connection -> [String: Any] in
            [
                "id": connection.id.uuidString,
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
        let authentication: AuthenticationMethod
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
            authentication = .privateKey(
                path: storedKeyPlaceholder,
                passphraseKeychainReference: passphrase.isEmpty ? nil : id.uuidString
            )
        case (false, true):
            var password = readStandardInput()
            if password.hasSuffix("\n") { password.removeLast() }
            guard !password.isEmpty else { throw CLIError(message: "stdin did not contain a password") }
            try vault.setPassword(password, for: id)
            authentication = .password(keychainReference: id.uuidString)
        default:
            throw CLIError.usage("pass exactly one of --key-stdin or --password-stdin")
        }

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
        private static let flagNames: Set<String> = ["key-stdin", "password-stdin", "own-location"]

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
