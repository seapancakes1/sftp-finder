import Foundation

/// Per-connection "last successful enumeration" timestamp, shared between the
/// main app and the File Provider extension via App Group UserDefaults. The
/// FPE writes after each successful remote listing (Enumerator.swift); the
/// FPE reads when building item userInfo so Finder can show a freshness
/// bucket in the right-click menu, and the main app reads when the user
/// clicks the "Last refresh info…" action.
public struct EnumerationTimestampStore: Sendable {
    public static let defaultSuiteName = "group.3VB6MP29FK.io.moor.Moor"

    /// Coarse freshness buckets surfaced as static right-click menu labels.
    /// Raw values are the exact strings matched by NSPredicate activation
    /// rules in FileProviderExtension/Info.plist — keep them stable.
    public enum Freshness: String, Sendable {
        case fresh         // < 60s
        case underFive     // < 5 min
        case underThirty   // < 30 min
        case overThirty    // ≥ 30 min
    }

    private let defaults: UserDefaults

    public init(suiteName: String = EnumerationTimestampStore.defaultSuiteName) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func record(connectionID: UUID, at date: Date = Date()) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.key(connectionID))
    }

    public func lastEnumerated(connectionID: UUID) -> Date? {
        let key = Self.key(connectionID)
        guard defaults.object(forKey: key) != nil else { return nil }
        let interval = defaults.double(forKey: key)
        guard interval > 0 else { return nil }
        return Date(timeIntervalSince1970: interval)
    }

    public func clear(connectionID: UUID) {
        defaults.removeObject(forKey: Self.key(connectionID))
    }

    /// Returns the bucket for a given "last enumerated" timestamp. Nil input
    /// means "never enumerated" and is distinct from `.overThirty` — callers
    /// should skip the bucketed action entirely for cold connections.
    public static func bucket(for lastEnumerated: Date?, now: Date = Date()) -> Freshness? {
        guard let lastEnumerated else { return nil }
        let elapsed = now.timeIntervalSince(lastEnumerated)
        if elapsed < 60 { return .fresh }
        if elapsed < 5 * 60 { return .underFive }
        if elapsed < 30 * 60 { return .underThirty }
        return .overThirty
    }

    private static func key(_ connectionID: UUID) -> String {
        "moor.enumeration.lastAt.\(connectionID.uuidString)"
    }
}
