import Foundation

public protocol ConnectionManager: AnyObject, Sendable {
    func list() async -> [ServerConnection]
    func add(_ connection: ServerConnection) async throws
    func update(_ connection: ServerConnection) async throws
    func remove(id: UUID) async throws
    func status(for id: UUID) async -> ConnectionStatus
}

public actor InMemoryConnectionManager: ConnectionManager {
    private var connections: [UUID: ServerConnection] = [:]
    private var statuses: [UUID: ConnectionStatus] = [:]

    public init() {}

    public func list() -> [ServerConnection] {
        Array(connections.values).sorted { $0.nickname.localizedCaseInsensitiveCompare($1.nickname) == .orderedAscending }
    }

    public func add(_ connection: ServerConnection) throws {
        connections[connection.id] = connection
        statuses[connection.id] = .disconnected
    }

    public func update(_ connection: ServerConnection) throws {
        guard connections[connection.id] != nil else { return }
        connections[connection.id] = connection
    }

    public func remove(id: UUID) throws {
        connections.removeValue(forKey: id)
        statuses.removeValue(forKey: id)
    }

    public func status(for id: UUID) -> ConnectionStatus {
        statuses[id] ?? .disconnected
    }
}
