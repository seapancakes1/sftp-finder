import Foundation

/// Per-event notification toggles. Defaults match PROJECT_PROMPT.md §Notifications.
public struct NotificationPreferences: Equatable, Codable, Sendable {
    public var connectionEstablished: Bool
    public var connectionLost: Bool
    public var uploadFailed: Bool
    public var largeTransferComplete: Bool

    public static let `default` = NotificationPreferences(
        connectionEstablished: false,
        connectionLost: true,
        uploadFailed: true,
        largeTransferComplete: true
    )

    public init(
        connectionEstablished: Bool = false,
        connectionLost: Bool = true,
        uploadFailed: Bool = true,
        largeTransferComplete: Bool = true
    ) {
        self.connectionEstablished = connectionEstablished
        self.connectionLost = connectionLost
        self.uploadFailed = uploadFailed
        self.largeTransferComplete = largeTransferComplete
    }
}

/// Simple UserDefaults-backed store for the preferences. Scoped to the main
/// app's sandbox domain — no cross-process sharing needed because only the
/// extension posts notifications based on app-side prefs (read from Keychain
/// via a separate mechanism if/when needed). For now the extension uses the
/// defaults without user overrides, which is acceptable for Phase 4.
public struct NotificationPreferencesStore: Sendable {
    private static let key = "moor.notificationPreferences.v1"
    private let defaults: @Sendable () -> UserDefaults

    public init(defaults: @escaping @Sendable () -> UserDefaults = { .standard }) {
        self.defaults = defaults
    }

    public func load() -> NotificationPreferences {
        guard let data = defaults().data(forKey: Self.key),
              let prefs = try? JSONDecoder().decode(NotificationPreferences.self, from: data) else {
            return .default
        }
        return prefs
    }

    public func save(_ prefs: NotificationPreferences) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        defaults().set(data, forKey: Self.key)
    }
}
