import Foundation
import Combine
import AppKit
import MoorCore

@MainActor
final class ConnectionListViewModel: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var addConnectionRequested: Bool = false
    @Published var editingConnection: ServerConnection?
    @Published var statuses: [UUID: ConnectionStatus] = [:]
    @Published var showOnboarding: Bool = false
    @Published var pendingSelection: UUID?

    let manager: ConnectionManager
    let vault: CredentialVault
    let domains: DomainManager
    let notifications = NotificationService()

    init(
        manager: ConnectionManager,
        vault: CredentialVault = CredentialVault(),
        domains: DomainManager = DomainManager()
    ) {
        self.manager = manager
        self.vault = vault
        self.domains = domains
    }

    convenience init() {
        // ConnectionStore lives in the shared Keychain access group — same
        // cross-process channel credentials already flow through.
        let store = (try? ConnectionStore()) ?? ConnectionStore(keychain: KeychainStore())
        self.init(manager: PersistentConnectionManager(store: store))
    }

    func refresh() async {
        connections = await manager.list()
        await bootstrapDomainsOnce()
    }

    func add(_ connection: ServerConnection, password: String?, passphrase: String?) async throws {
        if let password, case .password = connection.authentication {
            try vault.setPassword(password, for: connection.id)
        }
        if let passphrase, case .privateKey = connection.authentication {
            try vault.setPassphrase(passphrase, for: connection.id)
        }
        try await manager.add(connection)
        // A single umbrella domain hosts all servers — just prod Finder to
        // re-list the root so the new server folder appears.
        await domains.signalMoorRootRefresh()
        await refresh()
    }

    func update(_ connection: ServerConnection, password: String?, passphrase: String?) async throws {
        if let password, case .password = connection.authentication {
            try vault.setPassword(password, for: connection.id)
        }
        if let passphrase, case .privateKey = connection.authentication {
            try vault.setPassphrase(passphrase, for: connection.id)
        }
        try await manager.update(connection)
        // Nickname changes affect the server folder's display name. Signal
        // both the root (in case the alphabetical order shifts) and the
        // server subfolder itself.
        await domains.signalMoorRootRefresh()
        await domains.signalServerRefresh(for: connection.id)
        await refresh()
    }

    func remove(id: UUID) async throws {
        try await manager.remove(id: id)
        // Evict the server subfolder explicitly, then re-signal the root.
        // The two together make the removal visible in Finder without the
        // user having to hit Reset Finder Registration.
        await domains.evictRemovedServer(connectionID: id)
        await domains.signalMoorRootRefresh()
        await refresh()
    }

    func revealInFinder(_ connection: ServerConnection) async {
        do {
            guard let url = try await domains.userVisibleURL(for: connection.id) else {
                MoorLog.app.error("No user-visible URL for \(connection.id, privacy: .public)")
                return
            }
            // activateFileViewerSelecting brings Finder to the front AND
            // selects the target — the documented Reveal-in-Finder behaviour.
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            MoorLog.app.error("Reveal failed: \(String(describing: error), privacy: .public)")
        }
    }

    func refreshFinder(_ connection: ServerConnection) async {
        await domains.signalServerRefresh(for: connection.id)
    }

    func status(for connection: ServerConnection) -> ConnectionStatus {
        statuses[connection.id] ?? .disconnected
    }

    /// Attempts a test connection and tracks status transitions so the UI can
    /// pulse dots / surface notifications. Returns the fingerprint on success
    /// or a human-readable error message on failure.
    enum TestOutcome: Equatable {
        case success(fingerprint: String)
        case failure(message: String)
        case hostKeyMismatch(expected: KnownHost, actual: String)
    }

    let knownHosts = KnownHostStore()

    /// Forgets the stored fingerprint for a connection. The next Test
    /// Connection will TOFU-accept and persist whatever the server presents.
    func acceptNewHostKey(for connection: ServerConnection) async -> TestOutcome {
        try? knownHosts.forget(connectionID: connection.id)
        return await testAndTrackConnection(connection)
    }

    @discardableResult
    func testAndTrackConnection(_ connection: ServerConnection) async -> TestOutcome {
        statuses[connection.id] = .connecting
        do {
            let credentials = try vault.resolve(for: connection)
            let result = try await SFTPClientCitadel.testConnection(
                connectionID: connection.id,
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: credentials
            )
            statuses[connection.id] = .connected(since: Date())
            await notifications.post(.connectionEstablished(nickname: connection.nickname))
            let fingerprint = result.fingerprint?.display ?? "Connected"
            return .success(fingerprint: fingerprint)
        } catch let mismatch as HostKeyMismatchError {
            statuses[connection.id] = .failed(message: "Server identity changed")
            return .hostKeyMismatch(expected: mismatch.expected, actual: mismatch.actual.display)
        } catch {
            let message = HumanErrorFormatter.describe(error)
            statuses[connection.id] = .failed(message: message)
            return .failure(message: message)
        }
    }

    func openOnboardingGuide() { showOnboarding = true }

    /// Full-reset Finder state: unregisters and re-registers the Moor domain so
    /// any stale server folders Finder is caching get wiped. Use when Finder
    /// shows ghosts of deleted connections or when the app icon isn't picked
    /// up after a rebuild.
    func resetFinderRegistration() async {
        do {
            try await domains.resetMoorRegistration()
        } catch {
            MoorLog.app.error("Reset Finder failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Domain bootstrap

    private var didBootstrap = false

    /// One-time at first refresh: remove stale per-connection domains left
    /// over from the pre-umbrella-domain architecture, then ensure the
    /// "Moor" umbrella domain is registered.
    private func bootstrapDomainsOnce() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        await domains.removeLegacyDomains()
        do {
            try await domains.ensureMoorDomainRegistered()
            MoorLog.app.info("Moor umbrella domain registered")
            await domains.signalMoorRootRefresh()
        } catch {
            MoorLog.app.error("Failed to register Moor domain: \(String(describing: error), privacy: .public)")
        }
    }
}
