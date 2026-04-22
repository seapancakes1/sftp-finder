import Foundation
import Combine
import AppKit
import MoorCore

@MainActor
final class ConnectionListViewModel: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var addConnectionRequested: Bool = false
    @Published var editingConnection: ServerConnection?

    let manager: ConnectionManager
    let vault: CredentialVault
    let domains: DomainManager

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
        // App Group failure indicates a misconfigured build; fail loudly so it surfaces in dev.
        let store: ConnectionStore
        do {
            store = try ConnectionStore()
        } catch {
            MoorLog.app.error("ConnectionStore init failed: \(String(describing: error), privacy: .public) — falling back to standard defaults")
            store = ConnectionStore(defaults: .standard)
        }
        self.init(manager: PersistentConnectionManager(store: store))
    }

    func refresh() async {
        connections = await manager.list()
    }

    func add(_ connection: ServerConnection, password: String?, passphrase: String?) async throws {
        if let password, case .password = connection.authentication {
            try vault.setPassword(password, for: connection.id)
        }
        if let passphrase, case .privateKey = connection.authentication {
            try vault.setPassphrase(passphrase, for: connection.id)
        }
        try await manager.add(connection)
        // Register the domain so the connection appears in Finder. Failures are
        // non-fatal — the connection is saved, user can retry via "Reveal".
        do {
            try await domains.register(connection)
        } catch {
            MoorLog.app.error("Domain register failed for \(connection.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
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
        try? await domains.updateDisplayName(for: connection)
        await refresh()
    }

    func remove(id: UUID) async throws {
        try? await domains.unregister(id: id)
        try await manager.remove(id: id)
        await refresh()
    }

    func revealInFinder(_ connection: ServerConnection) async {
        do {
            guard let url = try await domains.userVisibleURL(for: connection.id) else {
                MoorLog.app.error("No user-visible URL for \(connection.id, privacy: .public)")
                return
            }
            _ = await MainActor.run { NSWorkspace.shared.open(url) }
        } catch {
            MoorLog.app.error("Reveal failed: \(String(describing: error), privacy: .public)")
        }
    }

    func refreshFinder(_ connection: ServerConnection) async {
        await domains.signalRefresh(for: connection.id)
    }
}
