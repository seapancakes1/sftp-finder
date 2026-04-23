import Foundation

/// Shared per-connection status (connected / syncing / failed / disconnected)
/// written by the main app's `ConnectionListViewModel` and by the File
/// Provider extension's background refresher; read by the FPE's item
/// builder so server-root folders carry a state-driven decoration badge.
/// Backed by the same App Group UserDefaults suite used by the other
/// plugin stores.
///
/// Each record also carries a `checkedAt` timestamp so callers can throttle
/// re-checks (e.g. the FPE only re-probes a connection whose last snapshot
/// is older than ~2 minutes).
public struct ConnectionStatusStore: Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.co.later.Moor"

    public enum Snapshot: String, Codable, Sendable {
        case connected
        case syncing
        case failed
        case idle
    }

    private struct Record: Codable, Sendable {
        let snapshot: Snapshot
        let at: Date
    }

    private let defaults: UserDefaults

    public init(suiteName: String = ConnectionStatusStore.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func write(_ snapshot: Snapshot, connectionID: UUID, at date: Date = Date()) {
        let record = Record(snapshot: snapshot, at: date)
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Self.key(connectionID))
    }

    public func read(connectionID: UUID) -> Snapshot {
        readRecord(connectionID: connectionID)?.snapshot ?? .idle
    }

    public func lastCheckedAt(connectionID: UUID) -> Date? {
        readRecord(connectionID: connectionID)?.at
    }

    public func clear(connectionID: UUID) {
        defaults.removeObject(forKey: Self.key(connectionID))
    }

    private func readRecord(connectionID: UUID) -> Record? {
        guard let data = defaults.data(forKey: Self.key(connectionID)),
              let record = try? JSONDecoder().decode(Record.self, from: data) else {
            return nil
        }
        return record
    }

    private static func key(_ connectionID: UUID) -> String {
        "moor.connection.status.\(connectionID.uuidString)"
    }
}

public extension ConnectionStatus {
    /// Collapses the view-model-facing status into the four states the FPE
    /// renders as distinct decorations. `disconnected` maps to `idle` so an
    /// untested connection gets no badge.
    var storeSnapshot: ConnectionStatusStore.Snapshot {
        switch self {
        case .connected: return .connected
        case .connecting: return .syncing
        case .failed: return .failed
        case .disconnected: return .idle
        }
    }
}
