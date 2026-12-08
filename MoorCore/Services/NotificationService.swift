import Foundation
import UserNotifications

public enum NotificationEvent: Sendable {
    case connectionEstablished(nickname: String)
    case connectionLost(nickname: String, reason: String?)
    case uploadFailed(filename: String, reason: String)
    case largeTransferComplete(filename: String, sizeBytes: Int64)
}

public struct NotificationService: Sendable {
    private let preferences: NotificationPreferencesStore
    private let center: @Sendable () -> UNUserNotificationCenter

    public init(
        preferences: NotificationPreferencesStore = NotificationPreferencesStore(),
        center: @escaping @Sendable () -> UNUserNotificationCenter = { .current() }
    ) {
        self.preferences = preferences
        self.center = center
    }

    /// Requests authorization if it hasn't been granted already. Called lazily
    /// before firing the first notification so a brand-new user isn't prompted
    /// at launch.
    public func requestAuthorizationIfNeeded() async {
        let current = center()
        let settings = await current.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await current.requestAuthorization(options: [.alert, .sound])
    }

    public func post(_ event: NotificationEvent) async {
        let prefs = preferences.load()
        guard shouldFire(event, prefs: prefs) else { return }
        await requestAuthorizationIfNeeded()
        let current = center()
        let settings = await current.notificationSettings()
        guard settings.authorizationStatus == .authorized else { return }

        let content = UNMutableNotificationContent()
        (content.title, content.body) = textFor(event)
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        try? await current.add(request)
    }

    /// Keys in a server alert's `userInfo`, for the click handler.
    public static let serverIDKey = "moor.serverID"
    public static let alertKindKey = "moor.alertKind"

    /// A server went offline, needs a sign-in, or came back (`ServerAlerts`).
    /// Governed by the "Connection lost" preference. Never asks for
    /// permission: the background agent may be the caller, and a prompt
    /// with no window behind it would be confusing. One notification per
    /// server: a newer one replaces the last ("back online" replaces
    /// "offline").
    public func post(_ alert: ServerAlerts.Alert) async {
        guard preferences.load().connectionLost else { return }
        let current = center()
        let settings = await current.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }

        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.threadIdentifier = "server-\(alert.serverID.uuidString)"
        content.userInfo = [Self.serverIDKey: alert.serverID.uuidString, Self.alertKindKey: alert.kind.rawValue]
        if alert.kind != .backOnline { content.sound = .default }
        let request = UNNotificationRequest(identifier: "moor.server.\(alert.serverID.uuidString)", content: content, trigger: nil)
        try? await current.add(request)
    }

    private func shouldFire(_ event: NotificationEvent, prefs: NotificationPreferences) -> Bool {
        switch event {
        case .connectionEstablished: return prefs.connectionEstablished
        case .connectionLost: return prefs.connectionLost
        case .uploadFailed: return prefs.uploadFailed
        case .largeTransferComplete: return prefs.largeTransferComplete
        }
    }

    private func textFor(_ event: NotificationEvent) -> (String, String) {
        switch event {
        case .connectionEstablished(let nickname):
            return ("Connected to \(nickname)", "Files are ready in Finder.")
        case .connectionLost(let nickname, let reason):
            return ("Lost connection to \(nickname)", reason ?? "Moor will try again when you interact with the server.")
        case .uploadFailed(let filename, let reason):
            return ("Upload failed: \(filename)", reason)
        case .largeTransferComplete(let filename, let sizeBytes):
            let mb = Double(sizeBytes) / 1_000_000
            return ("Finished transferring \(filename)", String(format: "%.1f MB", mb))
        }
    }
}
