import Foundation
import ServiceManagement
import MoorCore

/// Keeps Finder up to date with server-side changes while Moor's window
/// isn't open.
///
/// The File Provider extension only polls while it runs, and the system
/// ends it within seconds of going idle; something outside it has to wake
/// it when a poll is due (`ExtensionWatchdog`). The app does that while it
/// runs. This LaunchAgent does it the rest of the time: launchd starts
/// Moor's own binary with `--background-watchdog`, which runs only the
/// watchdog (and the server notifications, `ServerNotifier`), with no
/// window and without starting AppKit. It's the same
/// binary and bundle as the app, so it has the app's App Group and File
/// Provider access (a separate helper bundle wouldn't own the domains).
enum BackgroundUpdates {
    static let argument = "--background-watchdog"
    static let plistName = "io.moor.Moor.watchdog.plist"
    private static let configuredKey = "moor.backgroundUpdates.configured"

    static var service: SMAppService { SMAppService.agent(plistName: plistName) }

    /// Entry point for the LaunchAgent. Never returns; launchd restarts it
    /// if it exits.
    @MainActor
    static func runWatchdogForever() -> Never {
        MoorLog.app.notice("Background updates running")
        let watchdog = ExtensionWatchdog()
        let notifier = ServerNotifier(role: .backgroundAgent)
        Task { @MainActor in
            while true {
                watchdog.check()
                notifier.check()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        dispatchMain()
    }

    /// On by default: registers the agent the first time the app runs.
    /// After that the Settings toggle decides; turning it off sticks.
    ///
    /// While it's on, every launch registers it again. That's harmless when
    /// it's running, and loads it back into launchd if it was unloaded
    /// (`launchctl bootout`, e.g. by an install script so it doesn't start
    /// from a half-copied app); launchd refuses to load an SMAppService job
    /// any other way.
    @MainActor
    static func enableOnFirstLaunch(defaults: UserDefaults = .standard) {
        let firstLaunch = !defaults.bool(forKey: configuredKey)
        // Off in Settings (.notRegistered) or in System Settings
        // (.requiresApproval): leave it off.
        guard firstLaunch || service.status == .enabled else { return }
        defaults.set(true, forKey: configuredKey)
        do {
            try service.register()
        } catch {
            MoorLog.app.error("Couldn't turn on background updates: \(String(describing: error), privacy: .public)")
        }
    }

    @MainActor
    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) throws {
        defaults.set(true, forKey: configuredKey)
        if enabled {
            try service.register()
        } else {
            try service.unregister()
        }
    }
}
