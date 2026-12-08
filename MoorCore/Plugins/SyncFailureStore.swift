import Foundation

/// Per-connection record of File Provider operations that failed against the
/// remote server (upload, modify, rename, delete). Written by the FPE on every
/// catch path in `createItem` / `modifyItem` / `deleteItem`; read by the main
/// app's `ConnectionListViewModel` so the user sees a "Sync Issues" panel
/// instead of a silently desynced folder.
///
/// Backed by the same App Group UserDefaults suite as the other plugin stores
/// so the FPE can write while the main app is closed and the failures persist
/// until the user dismisses them.
public struct SyncFailureStore: Sendable {
    public static let defaultSuiteName = AppGroup.identifier

    /// How many failures we keep per connection. Old entries roll off the
    /// front of the list when the cap is hit so a runaway server doesn't
    /// fill UserDefaults.
    public static let perConnectionCap = 20

    private let defaults: UserDefaults

    public init(suiteName: String = SyncFailureStore.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Adds `failure`, replacing an earlier one about the same path and
    /// operation so retries don't fill the list.
    public func record(_ failure: SyncFailure, connectionID: UUID) {
        var existing = failures(connectionID: connectionID)
        existing.removeAll { $0.path == failure.path && $0.kind == failure.kind }
        existing.append(failure)
        if existing.count > Self.perConnectionCap {
            existing.removeFirst(existing.count - Self.perConnectionCap)
        }
        write(existing, connectionID: connectionID)
    }

    public func failures(connectionID: UUID) -> [SyncFailure] {
        guard let data = defaults.data(forKey: Self.key(connectionID)),
              let list = try? JSONDecoder().decode([SyncFailure].self, from: data) else {
            return []
        }
        return list
    }

    public func clear(failureID: UUID, connectionID: UUID) {
        var existing = failures(connectionID: connectionID)
        existing.removeAll { $0.id == failureID }
        if existing.isEmpty {
            defaults.removeObject(forKey: Self.key(connectionID))
        } else {
            write(existing, connectionID: connectionID)
        }
    }

    /// Drops failures about `path` once a later change to it went through.
    /// Conflict notices stay until the user dismisses them: the conflict
    /// copy is still there to sort out.
    public func clear(path: String, connectionID: UUID) {
        let existing = failures(connectionID: connectionID)
        let remaining = existing.filter { $0.path != path || $0.kind == .conflict }
        guard remaining.count != existing.count else { return }
        if remaining.isEmpty {
            defaults.removeObject(forKey: Self.key(connectionID))
        } else {
            write(remaining, connectionID: connectionID)
        }
    }

    public func clearAll(connectionID: UUID) {
        defaults.removeObject(forKey: Self.key(connectionID))
    }

    private func write(_ failures: [SyncFailure], connectionID: UUID) {
        guard let data = try? JSONEncoder().encode(failures) else { return }
        defaults.set(data, forKey: Self.key(connectionID))
    }

    private static func key(_ connectionID: UUID) -> String {
        "moor.sync.failures.\(connectionID.uuidString)"
    }
}

public struct SyncFailure: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case create
        case modify
        case rename
        case delete
        /// Edited on both sides; the local edit was kept as a copy.
        case conflict

        public var verb: String {
            switch self {
            case .create: return "Upload"
            case .modify: return "Update"
            case .rename: return "Rename"
            case .delete: return "Delete"
            case .conflict: return "Conflict"
            }
        }
    }

    public let id: UUID
    public let kind: Kind
    public let path: String
    public let filename: String
    public let reason: String
    public let at: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        path: String,
        filename: String,
        reason: String,
        at: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.path = path
        self.filename = filename
        self.reason = reason
        self.at = at
    }
}
