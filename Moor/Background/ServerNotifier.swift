import AppKit
import ServiceManagement
import MoorCore

/// Posts the notifications `ServerAlerts` decides on: a server went offline,
/// needs a sign-in, or came back. Runs every 10 s in the background agent
/// and in the app. Only one of them posts, so nothing is said twice: the
/// agent when background updates are on, otherwise the app.
@MainActor
final class ServerNotifier {
    enum Role { case app, backgroundAgent }

    private let role: Role
    private let service = NotificationService()
    private var checking = false

    init(role: Role) {
        self.role = role
    }

    func check() {
        guard !checking, isPoster else { return }
        checking = true
        Task {
            defer { checking = false }
            guard let connections = try? ConnectionStore().load(), !connections.isEmpty else { return }
            // Ask once there's a server to hear about, and only with a window
            // behind the prompt.
            if role == .app { await service.requestAuthorizationIfNeeded() }
            let servers = connections.map {
                ServerAlerts.Server(id: $0.id, name: $0.nickname, host: $0.host, status: SyncSharedState.status(for: $0.id))
            }
            let previous = ServerAlerts.loadRecord()
            let (alerts, record) = ServerAlerts.evaluate(servers, record: previous, now: Date())
            if record != previous { ServerAlerts.saveRecord(record) }
            for alert in alerts { await service.post(alert) }
        }
    }

    private var isPoster: Bool {
        let agentOn = BackgroundUpdates.service.status == .enabled
        return role == .backgroundAgent ? agentOn : !agentOn
    }

    /// A click on one of these notifications. A sign-in opens the server in
    /// Moor (where its password can be entered); the others open the
    /// server's folder in Finder.
    static func handleClick(userInfo: [AnyHashable: Any]) {
        guard let idText = userInfo[NotificationService.serverIDKey] as? String,
              let serverID = UUID(uuidString: idText) else { return }
        let kind = (userInfo[NotificationService.alertKindKey] as? String).flatMap(ServerAlerts.Alert.Kind.init(rawValue:))
        if kind == .signIn {
            var components = URLComponents()
            components.scheme = "moor"
            components.host = "connection"
            components.queryItems = [URLQueryItem(name: "id", value: serverID.uuidString)]
            if let url = components.url { NSWorkspace.shared.open(url) }
            return
        }
        Task {
            if let folder = try? await DomainManager().userVisibleURL(for: serverID) {
                NSWorkspace.shared.open(folder)
            }
        }
    }
}
