import Foundation
import Combine
import MoorCore

@MainActor
final class ConnectionListViewModel: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var addConnectionRequested: Bool = false
    @Published var editingConnection: ServerConnection?

    let manager: ConnectionManager
    let vault: CredentialVault

    init(manager: ConnectionManager, vault: CredentialVault = CredentialVault()) {
        self.manager = manager
        self.vault = vault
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
        await refresh()
    }

    func remove(id: UUID) async throws {
        try await manager.remove(id: id)
        await refresh()
    }
}
