import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft
import Sparkle
import UserNotifications

/// `Moor --cli …` runs a headless command and exits; `Moor
/// --background-watchdog` is the background-updates LaunchAgent (see
/// BackgroundUpdates); anything else starts the app.
@main
enum MoorEntryPoint {
    static func main() {
        // Older versions saved Keychain items that can't be read while the
        // Mac is locked; move them to the class the extension needs.
        KeychainStore().upgradeAccessibility()
        let arguments = CommandLine.arguments
        if arguments.count > 1, arguments[1] == "--cli" {
            MoorCLI.runAndExit(Array(arguments.dropFirst(2)))
        }
        if arguments.count > 1, arguments[1] == BackgroundUpdates.argument {
            MainActor.assumeIsolated { BackgroundUpdates.runWatchdogForever() }
        }
        if LaunchLocation.needsMove(Bundle.main.bundleURL) {
            MainActor.assumeIsolated { askToMoveAndQuit() }
        }
        MoorApp.main()
    }

    /// Opened from the disk image: say where Moor belongs and quit before it
    /// registers anything at a path that disappears on eject.
    @MainActor
    private static func askToMoveAndQuit() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate()
        let alert = NSAlert()
        alert.messageText = "Move Moor to Applications"
        alert.informativeText = "Moor is running from the disk image. Drag Moor into the Applications folder, then open it from there."
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        exit(0)
    }
}

struct MoorApp: App {
    @StateObject private var list = ConnectionListViewModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage("moor.hasSeenOnboarding") private var hasSeenOnboarding: Bool = false
    @Environment(\.openWindow) private var openWindow

    init() {
        // Activation policy is applied in AppDelegate.applicationDidFinishLaunching
        // so it happens after the dock icon is placed; setting it here too
        // early doesn't stick.

        // Plugin registration runs unconditionally; each plugin's hooks
        // internally gate on their enabled flag, so toggling mid-session is
        // safe without an unregister/re-register dance.
        MoorPluginRegistry.shared.register(MoorMinecraftPlugin())
    }

    var body: some Scene {
        Window("Moor", id: "main") {
            ContentView()
                .environmentObject(list)
                .frame(minWidth: 720, minHeight: 440)
                .task { await list.refresh() }
                .onAppear {
                    if !hasSeenOnboarding {
                        list.showOnboarding = true
                    }
                }
                .sheet(isPresented: $list.showOnboarding) {
                    OnboardingView(onGetStarted: {
                        hasSeenOnboarding = true
                        list.addConnectionRequested = true
                    })
                    .onDisappear { hasSeenOnboarding = true }
                }
                .sheet(item: $list.pendingDeleteRequest) { request in
                    if let connection = list.connections.first(where: { $0.id == request.connectionID }) {
                        DeleteRemoteFolderSheet(
                            model: DeleteRemoteFolderModel(
                                connection: connection,
                                path: request.path,
                                humanName: request.humanName,
                                reason: request.reason,
                                requiresTypedConfirmation: request.requiresTypedConfirmation,
                                vault: list.vault,
                                knownHosts: list.knownHosts,
                                domains: list.domains
                            ),
                            onDismiss: { list.pendingDeleteRequest = nil }
                        )
                    }
                }
                .sheet(item: $list.pendingDropAction) { action in
                    dropActionSheet(for: action)
                }
                .sheet(item: $list.pendingScanMods) { request in
                    if let model = list.activeScans[request.connectionID] {
                        ScanModsSheet(
                            model: model,
                            onDismiss: {
                                // `.results` means the user hit Cancel — tear
                                // the scan down. Terminal states keep the
                                // summary visible until Done is hit; drop the
                                // model then so activeScans doesn't leak.
                                list.cancelScanMods(for: request.connectionID)
                            }
                        )
                        .moorAdvisorySheet(list: list)
                    }
                }
                .sheet(item: $list.pendingScanPlugins) { request in
                    if let model = list.activePluginScans[request.connectionID] {
                        ScanPluginsSheet(
                            model: model,
                            onDismiss: {
                                list.cancelScanPlugins(for: request.connectionID)
                            }
                        )
                        .moorAdvisorySheet(list: list)
                    }
                }
                .sheet(item: $list.pendingConfigEditor) { request in
                    if let model = list.activeConfigEditors[request.connectionID] {
                        ConfigExplorerSheet(
                            model: model,
                            onDismiss: {
                                list.cancelConfigEditor(for: request.connectionID)
                            }
                        )
                        .moorAdvisorySheet(list: list)
                    }
                }
                .sheet(item: $list.pendingLogs) { request in
                    if let model = list.activeLogs[request.connectionID] {
                        LogsViewerSheet(
                            model: model,
                            onDismiss: {
                                list.cancelLogsViewer(for: request.connectionID)
                            }
                        )
                    }
                }
                .sheet(item: $list.pendingWorldExport) { request in
                    if let model = list.activeWorldExports[request.connectionID] {
                        WorldExportSheet(
                            model: model,
                            onDismiss: {
                                list.cancelWorldExport(for: request.connectionID)
                            }
                        )
                    }
                }
                .sheet(item: $list.pendingManualMCFolder) { request in
                    if let connection = list.connections.first(where: { $0.id == request.connectionID }) {
                        ManualMCFolderSheet(
                            model: ManualMCFolderModel(
                                connection: connection,
                                vault: list.vault,
                                knownHosts: list.knownHosts,
                                domains: list.domains
                            ),
                            onDismiss: {
                                list.pendingManualMCFolder = nil
                                list.didSetManualMCFolder()
                            }
                        )
                    }
                }
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .onAppear {
                    // Connect the AppKit menu bar to the live view model once
                    // the view hierarchy is up. Safe to call repeatedly;
                    // controller re-subscribes cleanly.
                    appDelegate.menuBar.bind(list: list, openMainWindow: openMainWindow)
                }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Moor") { openWindow(id: "about") }
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: appDelegate.updaterController.updater)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Connection") { list.addConnectionRequested = true }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("Show Welcome Guide") { list.showOnboarding = true }
            }
        }

        Window("About Moor", id: "about") {
            AboutView(updater: appDelegate.updaterController.updater)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Settings {
            SettingsView()
                .environmentObject(list)
        }
        // Menu bar is owned by AppDelegate.menuBar (AppKit NSStatusItem) so
        // the "Show in the menu bar" toggle can add/remove the icon live.
    }

    /// Closed-universe switch on every `ConnectionDropAction.Kind` — maps each
    /// plugin-returned drop action to the specific sheet that handles it.
    /// Models are looked up from the VM's active-drop dicts (prepared in
    /// `handleDrop` / `prepareModel`) rather than constructed inline —
    /// SwiftUI re-evaluates this closure on parent re-renders and a fresh
    /// model each time would discard the in-flight task silently.
    @ViewBuilder
    private func dropActionSheet(for action: ConnectionDropAction) -> some View {
        switch action.kind {
        case .installModpack(let fileURL, let connectionID):
            if let model = list.activeModpackInstalls[connectionID] {
                ModpackInstallSheet(
                    model: model,
                    onDismiss: {
                        list.clearDropModel(for: action)
                        list.pendingDropAction = nil
                        ConnectionListViewModel.cleanupSandboxCopies([fileURL])
                    }
                )
                .moorAdvisorySheet(list: list)
            }
        case .uploadJars(let sourceURLs, _, let connectionID):
            if let model = list.activeJarUploads[connectionID] {
                JarUploadSheet(
                    model: model,
                    onDismiss: {
                        list.clearDropModel(for: action)
                        list.pendingDropAction = nil
                        ConnectionListViewModel.cleanupSandboxCopies(sourceURLs)
                    }
                )
                .moorAdvisorySheet(list: list)
            }
        }
    }

    private func openMainWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isVisible }) == nil {
            if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
                existing.makeKeyAndOrderFront(nil)
            } else {
                NSWorkspace.shared.open(URL(string: "moor://open")!)
            }
        }
    }

    /// Handles moor:// URL scheme activations. Currently supports:
    ///   moor://open                     — just bring window to front
    ///   moor://connection?id=<UUID>     — focus a specific connection
    ///
    /// Invoked by the File Provider extension's "Show in Moor" right-click
    /// action, and available generally as a scheme for external launchers.
    private func handleIncomingURL(_ url: URL) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        guard url.scheme == "moor" else { return }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }

        switch url.host {
        case "connection":
            if let idValue = components.queryItems?.first(where: { $0.name == "id" })?.value,
               let uuid = UUID(uuidString: idValue) {
                Task { @MainActor in
                    await list.refresh()
                    list.pendingSelection = uuid
                }
            }

        case "delete-request":
            guard let serverValue = components.queryItems?.first(where: { $0.name == "server" })?.value,
                  let serverID = UUID(uuidString: serverValue),
                  let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
                  !path.isEmpty else {
                return
            }
            Task { @MainActor in
                await list.refresh()
                list.pendingSelection = serverID
                list.presentDeleteConfirmation(connectionID: serverID, path: path)
            }

        case "sync-failed":
            // FPE wrote a SyncFailure to App Group UserDefaults and asked us
            // to surface it. Bump the published version so listening views
            // re-read the store; focus the affected connection; post an OS
            // notification for the most recent failure on that connection.
            guard let serverValue = components.queryItems?.first(where: { $0.name == "server" })?.value,
                  let serverID = UUID(uuidString: serverValue) else {
                return
            }
            Task { @MainActor in
                list.bumpSyncFailureVersion()
                list.pendingSelection = serverID
                if let latest = list.syncFailures(for: serverID).last {
                    await list.notifyUploadFailed(latest)
                }
            }

        default:
            break
        }
    }
}

/// Bridges AppKit lifecycle bits SwiftUI doesn't expose cleanly yet:
/// - Dock reopen: when the user clicks the dock icon after closing the window,
///   bring the main window back rather than quitting.
/// - Dock icon toggle: reads the "Show in Dock" preference on launch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// AppKit-managed menu bar icon + menu. Lives on the delegate (not the
    /// SwiftUI App) so it survives scene lifecycle and can create/destroy
    /// the status item in response to the "Show in the menu bar" toggle.
    let menuBar = MenuBarController()

    /// Sparkle auto-updater. Owned by the delegate so it outlives scene
    /// lifecycle and is created exactly once per process. `startingUpdater:
    /// true` means Sparkle begins its background schedule (daily check by
    /// default) as soon as the app finishes launching — the SUFeedURL +
    /// SUPublicEDKey in Info.plist drive the feed; the mach-lookup
    /// entitlements in Moor.entitlements let the sandboxed installer
    /// service run.
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launch finishes, so a click that launched the app arrives.
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let showDock = UserDefaults.standard.object(forKey: "moor.showDockIcon") as? Bool ?? true
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
        BackgroundUpdates.enableOnFirstLaunch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in sender.windows where window.identifier?.rawValue == "main" {
                window.makeKeyAndOrderFront(nil)
                return true
            }
        }
        return true
    }

    /// Keep the app running in the menu bar after the main window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// With background updates off, nothing keeps Finder current once the
    /// app is gone, so lock every server first (`FinderLock`): downloads are
    /// evicted, and anything opened later is listed or downloaded live.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard BackgroundUpdates.service.status != .enabled else { return .terminateNow }
        Task {
            let domains = (try? await DomainManager().domains()) ?? []
            MoorLog.app.notice("Background updates are off: locking \(domains.count, privacy: .public) Finder location(s) before quitting")
            _ = await FinderEvictor().evictEverything(in: domains, deadline: Date().addingTimeInterval(15))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        await MainActor.run { ServerNotifier.handleClick(userInfo: userInfo) }
    }

    /// Show Moor's notifications even while the app is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
