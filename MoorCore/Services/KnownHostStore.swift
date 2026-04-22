import Foundation

/// Persists a trust decision per connection in the shared Keychain. Both the
/// main app and the File Provider extension read from the same store, so a
/// host approved from the main app's Test Connection flow is trusted by the
/// extension at its next SFTP connect.
public struct KnownHostStore: Sendable {
    private static let account = "moor.knownhosts.v1"
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    public func all() -> [KnownHost] {
        guard let json = try? keychain.string(for: Self.account),
              let data = json.data(using: .utf8),
              let hosts = try? JSONDecoder().decode([KnownHost].self, from: data) else {
            return []
        }
        return hosts
    }

    public func host(for connectionID: UUID) -> KnownHost? {
        all().first(where: { $0.connectionID == connectionID })
    }

    public func trust(_ host: KnownHost) throws {
        var hosts = all()
        hosts.removeAll(where: { $0.connectionID == host.connectionID })
        hosts.append(host)
        try save(hosts)
    }

    public func forget(connectionID: UUID) throws {
        var hosts = all()
        hosts.removeAll(where: { $0.connectionID == connectionID })
        try save(hosts)
    }

    public func updateLastVerified(_ host: KnownHost) {
        var updated = host
        updated.lastVerified = Date()
        try? trust(updated)
    }

    private func save(_ hosts: [KnownHost]) throws {
        let data = try JSONEncoder().encode(hosts)
        guard let json = String(data: data, encoding: .utf8) else { return }
        try keychain.set(json, for: Self.account)
    }
}
