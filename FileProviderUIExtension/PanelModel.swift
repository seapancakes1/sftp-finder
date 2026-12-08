import AppKit
import FileProvider
import MoorCore

/// State and actions for the Finder-hosted panels.
@MainActor
final class PanelModel: ObservableObject {
    enum Mode { case signIn, status }

    struct Actions {
        var finish: () -> Void
        var cancel: () -> Void
    }

    enum Phase {
        case loading
        /// More than one server could be meant (e.g. the system's sign-in
        /// request names none and several need one).
        case choose([ServerConnection])
        case signIn(ServerConnection)
        case status(ServerConnection)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var status: ServerSyncStatus?
    @Published var password = ""
    @Published private(set) var isWorking = false
    @Published private(set) var problem: String?

    let mode: Mode
    let actions: Actions
    private let domainIdentifier: String?
    private let itemIdentifiers: [NSFileProviderItemIdentifier]

    init(mode: Mode, domainIdentifier: String?, itemIdentifiers: [NSFileProviderItemIdentifier], actions: Actions) {
        self.mode = mode
        self.domainIdentifier = domainIdentifier
        self.itemIdentifiers = itemIdentifiers
        self.actions = actions
    }

    // MARK: - Finding the server

    func load() async {
        let connections: [ServerConnection]
        do {
            connections = try ConnectionStore().load()
        } catch {
            phase = .failed("Moor couldn't read its server list (\(error.localizedDescription)). If this Mac was just started, unlock it and try again.")
            return
        }
        let inDomain = connections.filter { belongsToDomain($0) }
        if let server = await resolveServer(in: inDomain) {
            open(server)
            return
        }
        // Nothing identified the server: offer the ones with a matching problem.
        let wanted: Set<ServerSyncStatus.Health> = mode == .signIn ? [.signInProblem] : [.offline, .signInProblem]
        let troubled = inDomain.filter { SyncSharedState.status(for: $0.id).map { wanted.contains($0.health) } ?? false }
        let candidates = troubled.isEmpty ? inDomain : troubled
        switch candidates.count {
        case 0: phase = .failed("Moor doesn't have any servers here.")
        case 1: open(candidates[0])
        default: phase = .choose(candidates)
        }
    }

    func choose(_ server: ServerConnection) {
        open(server)
    }

    private func open(_ server: ServerConnection) {
        status = SyncSharedState.status(for: server.id)
        problem = nil
        password = ""
        phase = mode == .signIn ? .signIn(server) : .status(server)
    }

    private func belongsToDomain(_ connection: ServerConnection) -> Bool {
        switch domainIdentifier.flatMap(SyncDomainKind.init(domainIdentifier:)) {
        case .single(let id): return connection.id == id
        case .umbrella: return connection.finderPresentation == .umbrella
        case nil: return true
        }
    }

    /// A server folder's identifier names its server. For anything else,
    /// compare where Finder shows the item with where it shows each server.
    // TODO(verify): a forum report (developer.apple.com/forums/thread/798024)
    // says some systems pass internal identifiers here; then the URL lookup
    // fails too and `load` falls back to asking.
    private func resolveServer(in connections: [ServerConnection]) async -> ServerConnection? {
        if case .single(let id) = domainIdentifier.flatMap(SyncDomainKind.init(domainIdentifier:)) {
            return connections.first { $0.id == id }
        }
        for identifier in itemIdentifiers {
            if case .server(let id) = SyncItemID(rawValue: identifier.rawValue),
               let match = connections.first(where: { $0.id == id }) {
                return match
            }
        }
        guard let manager = await manager(), let identifier = itemIdentifiers.first,
              let itemURL = try? await manager.getUserVisibleURL(for: identifier) else { return nil }
        let itemPath = itemURL.standardizedFileURL.path
        let domains = DomainManager()
        for connection in connections {
            guard let serverURL = try? await domains.userVisibleURL(for: connection.id) else { continue }
            let serverPath = serverURL.standardizedFileURL.path
            if itemPath == serverPath || itemPath.hasPrefix(serverPath + "/") { return connection }
        }
        return nil
    }

    private func manager() async -> NSFileProviderManager? {
        guard let domainIdentifier,
              let domain = (try? await DomainManager().domains())?.first(where: { $0.identifier.rawValue == domainIdentifier })
        else { return nil }
        return NSFileProviderManager(for: domain)
    }

    // MARK: - Sign in

    var canSubmitPassword: Bool { !password.isEmpty && !isWorking }

    /// Tries the password once (servers ban clients that keep failing), and
    /// saves it only if the server accepts it.
    func signIn(_ server: ServerConnection) async {
        guard canSubmitPassword else { return }
        let candidate = password
        isWorking = true
        problem = nil
        defer { isWorking = false }
        do {
            let fileSystem = try RemoteFileSystems.make(connection: server, credentials: { .password(candidate) })
            defer { Task { await fileSystem.shutdown() } }
            let root = server.defaultRemotePath.map(RemotePath.normalizeUserInput) ?? RemotePath.rootPath
            _ = try await fileSystem.list(root)
        } catch let error as RemoteError {
            switch error {
            case .authenticationFailed:
                problem = "The server didn't accept that password for \(server.username)."
            case .hostKeyMismatch:
                problem = "The server's identity changed since Moor last connected. Open Moor to review it before signing in."
            case .unreachable, .timedOut, .connectionLost:
                problem = "Moor couldn't reach \(server.host) to check the password. Try again when it's online."
            default:
                // Signed in, but the folder couldn't be listed (e.g. it was
                // removed): the password itself is good.
                await save(candidate, for: server)
            }
            return
        } catch {
            problem = error.localizedDescription
            return
        }
        await save(candidate, for: server)
    }

    private func save(_ password: String, for server: ServerConnection) async {
        do {
            try CredentialVault().setPassword(password, for: server.id)
        } catch {
            problem = "Moor couldn't save the password: \(error.localizedDescription)"
            return
        }
        // New credentials give the server a new session pool (no sign-in
        // cooldown) on the extension's next configuration check, which the
        // working-set signal triggers.
        SyncSharedState.bumpCredentialRevision(serverID: server.id)
        SyncSharedState.requestRescan(serverID: server.id, path: nil)
        ConnectionChangeNotifier.post()
        await wakeExtension()
        actions.finish()
    }

    // MARK: - Status

    /// Asks the extension to try the server now and follows the result for
    /// a few seconds.
    func tryNow(_ server: ServerConnection) async {
        isWorking = true
        problem = nil
        defer { isWorking = false }
        let asked = Date()
        SyncSharedState.requestRescan(serverID: server.id, path: nil, at: asked)
        await wakeExtension()
        for _ in 0..<15 {
            try? await Task.sleep(for: .seconds(1))
            guard let latest = SyncSharedState.status(for: server.id) else { continue }
            status = latest
            if latest.health == .connected, (latest.lastContact ?? .distantPast) >= asked { return }
        }
        if status?.health != .connected {
            problem = "Still can't reach \(server.host). Moor keeps trying in the background."
        }
    }

    func showSignIn(_ server: ServerConnection) {
        problem = nil
        password = ""
        phase = .signIn(server)
    }

    func openMoor(_ server: ServerConnection?) {
        var components = URLComponents()
        components.scheme = "moor"
        components.host = "connection"
        if let server { components.queryItems = [URLQueryItem(name: "id", value: server.id.uuidString)] }
        if let url = components.url { NSWorkspace.shared.open(url) }
        actions.finish()
    }

    private func wakeExtension() async {
        guard let domainIdentifier else { return }
        await DomainManager().signalWorkingSet(domainIdentifier: domainIdentifier)
    }
}
