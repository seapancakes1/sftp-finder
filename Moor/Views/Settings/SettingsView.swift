import ServiceManagement
import SwiftUI
import MoorCore

struct SettingsView: View {
    @EnvironmentObject private var list: ConnectionListViewModel

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
                .frame(width: 460, height: 470)

            NotificationSettingsView()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .frame(width: 460, height: 260)

            PluginsSettingsView()
                .tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }
                .frame(width: 520, height: 320)

            TrustedHostsView()
                .tabItem { Label("Trusted Hosts", systemImage: "lock.shield") }
                .frame(width: 520, height: 320)
        }
        .padding(20)
    }
}

private struct PluginsSettingsView: View {
    private let plugins: [any MoorPlugin] = MoorPluginRegistry.shared.allPlugins()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Plugins add optional feature layers to Moor. Turn one off to hide its features everywhere. You can turn it back on any time.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if plugins.isEmpty {
                emptyState
            } else {
                Form {
                    Section {
                        ForEach(plugins, id: \.id) { plugin in
                            PluginRow(plugin: plugin)
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "puzzlepiece.extension")
                .font(.title)
                .foregroundStyle(.tertiary)
            Text("No plugins installed")
                .font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 24)
    }
}

private struct PluginRow: View {
    let plugin: any MoorPlugin
    @AppStorage private var enabled: Bool

    init(plugin: any MoorPlugin) {
        self.plugin = plugin
        self._enabled = AppStorage(
            wrappedValue: plugin.defaultEnabled,
            "moor.plugin.\(plugin.id).enabled",
            store: UserDefaults(suiteName: PluginEnabledStore.defaultSuiteName) ?? .standard
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: plugin.iconSystemName)
                .font(.title2)
                .frame(width: 28, height: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(plugin.displayName)
                    .font(.body)
                    .fontWeight(.medium)
                Text(plugin.id)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: $enabled)
                .labelsHidden()
        }
        .padding(.vertical, 2)
    }
}

private struct GeneralSettingsView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @AppStorage("moor.showMenuBarIcon") private var showMenuBarIcon: Bool = true
    @AppStorage("moor.showDockIcon") private var showDockIcon: Bool = true
    @AppStorage(ConnectionListViewModel.updateCheckerEnabledKey) private var updateCheckerEnabled: Bool = true
    @State private var isResetting = false
    @State private var resetDidComplete = false
    @State private var showFinderTip = false

    var body: some View {
        Form {
            Section {
                Toggle("Show in the menu bar", isOn: $showMenuBarIcon)
                Text("The sailboat icon in the top-right menu bar. Takes effect immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Show in the Dock", isOn: $showDockIcon)
                Text("Turn off to run Moor as a menu bar app only. Takes effect on next launch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } footer: {
                if !showMenuBarIcon && !showDockIcon {
                    Label("With both off, Moor has no icon. Open it again from Spotlight to return to Settings.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                BackgroundUpdatesToggle()
                OpenAtLoginToggle()
            }

            Section("Minecraft") {
                Toggle("Check for mod updates in the background", isOn: $updateCheckerEnabled)
                Text("Once per day on app launch, Moor queries Modrinth for each Minecraft server's mods and shows a badge in the sidebar when newer compatible versions exist. Off to disable entirely; no data is sent to Modrinth when off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Finder") {
                HStack {
                    Button("Reset Finder Registration") {
                        Task {
                            isResetting = true
                            await list.resetFinderRegistration()
                            isResetting = false
                            resetDidComplete = true
                        }
                    }
                    .disabled(isResetting)
                    if isResetting { ProgressView().controlSize(.small) }
                    if resetDidComplete {
                        Label("Done", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }
                }
                Text("Use this if Moor's folders in Finder look stale, show the wrong icon, or fail to refresh.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Not seeing Moor in Finder?") { showFinderTip = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .popover(isPresented: $showFinderTip, arrowEdge: .bottom) {
                        FinderSidebarTip()
                            .padding(14)
                            .frame(width: 280)
                    }
            }
        }
        .formStyle(.grouped)
    }
}

private struct NotificationSettingsView: View {
    @State private var prefs: NotificationPreferences = NotificationPreferencesStore().load()
    private let store = NotificationPreferencesStore()

    var body: some View {
        Form {
            Section {
                Toggle("Connection established", isOn: binding(\.connectionEstablished))
                Toggle("Server offline or needs a sign-in", isOn: binding(\.connectionLost))
                Toggle("Upload failed", isOn: binding(\.uploadFailed))
                Toggle("Large transfer complete (over 100 MB)", isOn: binding(\.largeTransferComplete))
            } footer: {
                Text("Moor will ask for notification permission the first time it needs it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func binding(_ keyPath: WritableKeyPath<NotificationPreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { prefs[keyPath: keyPath] },
            set: { newValue in
                prefs[keyPath: keyPath] = newValue
                store.save(prefs)
            }
        )
    }
}

private struct TrustedHostsView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @State private var hosts: [KnownHost] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Servers whose identity Moor has memorized. Removing a host forces re-verification on the next connect.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if hosts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.title)
                        .foregroundStyle(.tertiary)
                    Text("No trusted hosts yet")
                        .font(.headline)
                    Text("Connect to a server (Test Connection) to record its host key here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 24)
            } else {
                Table(hosts) {
                    TableColumn("Server") { host in
                        Text(displayName(for: host))
                    }
                    TableColumn("Fingerprint") { host in
                        Text(host.fingerprintSHA256)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    TableColumn("First trusted") { host in
                        Text(host.firstSeen.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TableColumn("") { host in
                        Button("Forget") {
                            try? list.knownHosts.forget(connectionID: host.connectionID)
                            reload()
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                        .font(.caption)
                    }
                }
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        hosts = list.knownHosts.all().sorted { $0.host < $1.host }
    }

    private func displayName(for host: KnownHost) -> String {
        if let connection = list.connections.first(where: { $0.id == host.connectionID }) {
            return "\(connection.nickname) (\(host.host):\(String(host.port)))"
        }
        return "\(host.host):\(String(host.port))"
    }
}

/// The background-updates LaunchAgent (BackgroundUpdates). On by default.
private struct BackgroundUpdatesToggle: View {
    @State private var status = BackgroundUpdates.service.status
    @State private var errorMessage: String?

    var body: some View {
        Toggle("Keep Finder up to date in the background", isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { setEnabled($0) }
        ))
        Text("Changes made on your servers keep showing up in Finder when Moor isn't open. Uses almost no memory or power.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if status == .requiresApproval {
            HStack {
                Label("Allow Moor under \u{201C}Allow in the Background\u{201D} in Login Items to finish.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        if let errorMessage {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            try BackgroundUpdates.setEnabled(enabled)
        } catch {
            errorMessage = "Couldn't change background updates: \(error.localizedDescription)"
        }
        status = BackgroundUpdates.service.status
    }
}

/// Registers Moor itself as a login item, so its window and menu bar item
/// are there after a restart. Background updates don't need it.
private struct OpenAtLoginToggle: View {
    @State private var status = SMAppService.mainApp.status
    @State private var errorMessage: String?

    var body: some View {
        Toggle("Open Moor at login", isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { setEnabled($0) }
        ))
        if status == .requiresApproval {
            HStack {
                Label("Allow Moor in Login Items to finish.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        if let errorMessage {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = "Couldn't change the login item: \(error.localizedDescription)"
        }
        status = SMAppService.mainApp.status
    }
}
