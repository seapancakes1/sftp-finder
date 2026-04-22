import SwiftUI
import MoorCore

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
                .frame(width: 440, height: 200)

            NotificationSettingsView()
                .tabItem { Label("Notifications", systemImage: "bell") }
                .frame(width: 440, height: 260)
        }
        .padding(20)
    }
}

private struct GeneralSettingsView: View {
    @AppStorage("moor.showDockIcon") private var showDockIcon: Bool = true

    var body: some View {
        Form {
            Section {
                Toggle("Show in the Dock", isOn: $showDockIcon)
                Text("Turn off to run Moor as a menu bar app only. Takes effect on next launch.")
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
