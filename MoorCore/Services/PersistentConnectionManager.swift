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

    /// Re-reads the store so changes from other processes (the `--cli`
    /// mode) show up; keeps the last good list if the Keychain read fails.
    public func list() async -> [ServerConnection] {
        if let fresh = try? store.load() {
            cache = Self.sorted(fresh)
            loaded = true
        } else {
            ensureLoaded()
        }
        return cache
    }

    // Mutations read the store fresh and throw if it can't be read: saving
    // a list built from a failed read would wipe every other connection,
    // and another process may have changed the list since our last read.

    public func add(_ connection: ServerConnection) async throws {
        var all = try store.load()
        all.removeAll { $0.id == connection.id }
        all.append(connection)
        all = Self.sorted(all)
        try store.save(all)
        cache = all
        loaded = true
        statuses[connection.id] = .disconnected
    }

    public func update(_ connection: ServerConnection) async throws {
        var all = try store.load()
        guard let idx = all.firstIndex(where: { $0.id == connection.id }) else { return }
        all[idx] = connection
        all = Self.sorted(all)
        try store.save(all)
        cache = all
        loaded = true
    }

    public func remove(id: UUID) async throws {
        var all = try store.load()
        all.removeAll { $0.id == id }
        try store.save(all)
        cache = all
        loaded = true
        statuses.removeValue(forKey: id)
        try? vault.removeAll(for: id)
        try? knownHosts.forget(connectionID: id)
    }

    private static func sorted(_ connections: [ServerConnection]) -> [ServerConnection] {
        connections.sorted { $0.nickname.localizedCaseInsensitiveCompare($1.nickname) == .orderedAscending }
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
