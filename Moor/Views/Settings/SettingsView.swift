import SwiftUI
import MoorCore

struct SettingsView: View {
    @EnvironmentObject private var list: ConnectionListViewModel

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
                .frame(width: 460, height: 300)

            NotificationSettingsView()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .frame(width: 460, height: 260)
        }
        .padding(20)
    }
}

private struct GeneralSettingsView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @AppStorage("moor.showDockIcon") private var showDockIcon: Bool = true
    @State private var isResetting = false
    @State private var resetDidComplete = false

    var body: some View {
        Form {
            Section {
                Toggle("Show in the Dock", isOn: $showDockIcon)
                Text("Turn off to run Moor as a menu bar app only. Takes effect on next launch.")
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
                            .transition(.opacity)
                    }
                }
                Text("Fixes stale folders, ghost connections, or a missing app icon in the sidebar by unregistering and re-registering the Moor domain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                Toggle("Connection lost", isOn: binding(\.connectionLost))
                Toggle("Upload failed", isOn: binding(\.uploadFailed))
                Toggle("Large transfer complete (over 100 MB)", isOn: binding(\.largeTransferComplete))
            } footer: {
                Text("Moor asks permission the first time a notification fires.")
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
