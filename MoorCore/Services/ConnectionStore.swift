import Foundation

public enum ConnectionStoreError: Error, Equatable {
    case appGroupUnavailable
    case encodingFailed
    case decodingFailed
}

/// Persists non-secret connection metadata in an App-Group-scoped UserDefaults
/// so the main app and File Provider extension see the same list.
/// Secrets (passwords, passphrases, key references) live in Keychain — never here.
public struct ConnectionStore: @unchecked Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.co.later.Moor"
    private static let storageKey = "moor.connections.v1"

    private let defaults: UserDefaults

    public init(suiteName: String = ConnectionStore.defaultSuiteName) throws {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw ConnectionStoreError.appGroupUnavailable
        }
        self.defaults = defaults
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func load() throws -> [ServerConnection] {
        guard let data = defaults.data(forKey: Self.storageKey) else { return [] }
        do {
            return try JSONDecoder().decode([ServerConnection].self, from: data)
        } catch {
            throw ConnectionStoreError.decodingFailed
        }
    }

    public func save(_ connections: [ServerConnection]) throws {
        do {
            let data = try JSONEncoder().encode(connections)
            defaults.set(data, forKey: Self.storageKey)
        } catch {
            throw ConnectionStoreError.encodingFailed
        }
    }
}
