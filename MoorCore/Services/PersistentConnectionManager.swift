import Foundation

public actor PersistentConnectionManager: ConnectionManager {
    private let store: ConnectionStore
    private let vault: CredentialVault
    private let knownHosts: KnownHostStore
    private var cache: [ServerConnection] = []
    private var statuses: [UUID: ConnectionStatus] = [:]
    private var loaded = false

    public init(
        store: ConnectionStore,
        vault: CredentialVault = CredentialVault(),
        knownHosts: KnownHostStore = KnownHostStore()
    ) {
        self.store = store
        self.vault = vault
        self.knownHosts = knownHosts
    }

    public func list() async -> [ServerConnection] {
        ensureLoaded()
        return cache
    }

    public func add(_ connection: ServerConnection) async throws {
        ensureLoaded()
        cache.append(connection)
        cache.sort { $0.nickname.localizedCaseInsensitiveCompare($1.nickname) == .orderedAscending }
        statuses[connection.id] = .disconnected
        try store.save(cache)
    }

    public func update(_ connection: ServerConnection) async throws {
        ensureLoaded()
        guard let idx = cache.firstIndex(where: { $0.id == connection.id }) else { return }
        cache[idx] = connection
        cache.sort { $0.nickname.localizedCaseInsensitiveCompare($1.nickname) == .orderedAscending }
        try store.save(cache)
    }

    public func remove(id: UUID) async throws {
        ensureLoaded()
        cache.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        try? vault.removeAll(for: id)
        try? knownHosts.forget(connectionID: id)
        try store.save(cache)
    }

    public func status(for id: UUID) async -> ConnectionStatus {
        statuses[id] ?? .disconnected
    }

    public func setStatus(_ status: ConnectionStatus, for id: UUID) {
        statuses[id] = status
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        cache = (try? store.load()) ?? []
        loaded = true
    }
}
