import Foundation

/// The trusted-host list exists but can't be read right now (for example,
/// an item from an older version while the Mac is locked).
public struct KnownHostStoreUnreadable: LocalizedError, Equatable {
    public let detail: String
    public var errorDescription: String? {
        "Moor couldn't read the server identities it trusts (\(detail)). If this Mac is locked, unlock it."
    }
}

/// Persists a trust decision per connection in the shared Keychain. Both the
/// main app and the File Provider extension read from the same store, so a
/// host approved from the main app's Test Connection flow is trusted by the
/// extension at its next SFTP connect.
public struct KnownHostStore: Sendable {
    private static let account = "moor.knownhosts.v1"
    /// Serializes this process's access. Every host lives in one Keychain
    /// item, so `trust`/`forget` are read-modify-write: concurrent first
    /// connects (a session pool opens several at once) could otherwise drop
    /// each other's entries. Concurrent SecItem calls against the legacy
    /// file-based keychain (no access group, as in unit tests) can also
    /// deadlock inside Security.framework. Doesn't cover other processes.
    private static let lock = NSLock()
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    /// For display: an unreadable list shows as empty.
    public func all() -> [KnownHost] {
        Self.lock.withLock { (try? load()) ?? [] }
    }

    /// The trusted identity for a connection, or nil if none was saved.
    /// Throws when the list can't be read: treating that as "unknown host"
    /// would let trust-on-first-use accept any key.
    public func host(for connectionID: UUID) throws -> KnownHost? {
        try Self.lock.withLock { try load() }.first(where: { $0.connectionID == connectionID })
    }

    /// The lock covers this process only, and the app and the extension
    /// share the item: a save from the other process landing between this
    /// one's read and write would drop this entry. So read back, and merge
    /// again if it's missing.
    public func trust(_ host: KnownHost) throws {
        try Self.lock.withLock {
            for _ in 0..<3 {
                var hosts = try load()
                hosts.removeAll(where: { $0.connectionID == host.connectionID })
                hosts.append(host)
                try save(hosts)
                let saved = try load().first(where: { $0.connectionID == host.connectionID })
                if saved?.fingerprintSHA256 == host.fingerprintSHA256 { return }
            }
            throw KnownHostStoreUnreadable(detail: "another process kept replacing the list")
        }
    }

    public func forget(connectionID: UUID) throws {
        try Self.lock.withLock {
            var hosts = try load()
            hosts.removeAll(where: { $0.connectionID == connectionID })
            try save(hosts)
        }
    }

    /// Saved at most once a day: every connect from the app and the
    /// extension verifies, and each save is a read-modify-write of the
    /// shared list that could race the other process.
    public func updateLastVerified(_ host: KnownHost, now: Date = Date()) {
        if now.timeIntervalSince(host.lastVerified) < 24 * 60 * 60 { return }
        var updated = host
        updated.lastVerified = now
        try? trust(updated)
    }

    /// Nothing saved yet is an empty list; anything else unreadable throws,
    /// so a read-modify-write never replaces the list with a partial one.
    private func load() throws -> [KnownHost] {
        let json: String
        do {
            json = try keychain.string(for: Self.account)
        } catch KeychainError.itemNotFound {
            return []
        } catch {
            throw KnownHostStoreUnreadable(detail: String(describing: error))
        }
        guard let data = json.data(using: .utf8) else { throw KnownHostStoreUnreadable(detail: "not text") }
        do {
            return try JSONDecoder().decode([KnownHost].self, from: data)
        } catch {
            throw KnownHostStoreUnreadable(detail: "damaged: \(error)")
        }
    }

    private func save(_ hosts: [KnownHost]) throws {
        let data = try JSONEncoder().encode(hosts)
        guard let json = String(data: data, encoding: .utf8) else { return }
        try keychain.set(json, for: Self.account)
    }
}
