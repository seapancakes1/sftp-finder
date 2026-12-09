import Foundation
import notify

/// Tells other Moor processes (the app, the `--cli` mode) that the saved
/// connection list changed. Uses a Darwin notification named under the
/// App Group, which the sandbox allows between the group's processes.
public enum ConnectionChangeNotifier {
    public static let name = "\(AppGroup.identifier).connections-changed"

    public static func post() {
        notify_post(name)
    }

    /// Calls `handler` on the main queue after each `post()` from any
    /// process. Keep the returned token; pass it to `stop` to unregister.
    @discardableResult
    public static func observe(_ handler: @escaping @Sendable () -> Void) -> Int32 {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status = notify_register_dispatch(name, &token, DispatchQueue.main) { _ in handler() }
        if status != NOTIFY_STATUS_OK {
            MoorLog.app.error("ConnectionChangeNotifier: register failed (\(status, privacy: .public))")
        }
        return token
    }

    public static func stop(_ token: Int32) {
        guard token != NOTIFY_TOKEN_INVALID else { return }
        notify_cancel(token)
    }
}
