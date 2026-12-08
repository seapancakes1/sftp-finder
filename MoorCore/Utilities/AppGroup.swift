import Foundation

/// The App Group shared by the Moor app and its File Provider extension.
///
/// macOS 15+ protects App Group containers. A process gets access without a
/// prompt only if the group ID starts with its Team ID, or if a provisioning
/// profile authorizes the group. A headless File Provider extension can't
/// answer a prompt, so an unauthorized group silently stops sharing data with
/// it. v1 used `group.3VB6MP29FK.io.moor.Moor`, which the profiles never
/// authorized. The team-prefixed form below needs no profile entry.
public enum AppGroup {
    public static let identifier = "3VB6MP29FK.io.moor.Moor"

    /// Shared UserDefaults suite. Falls back to `.standard` (logged) so that
    /// unit tests without the entitlement still run.
    public static var defaults: UserDefaults {
        if let suite = UserDefaults(suiteName: identifier) { return suite }
        MoorLog.app.error("AppGroup: suite \(identifier, privacy: .public) unavailable; falling back to .standard")
        return .standard
    }

    /// The shared container directory, or nil when the process lacks the
    /// entitlement.
    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }
}
