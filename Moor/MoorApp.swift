import SwiftUI
import MoorCore

@main
struct MoorApp: App {
    @StateObject private var list = ConnectionListViewModel()

    var body: some Scene {
        WindowGroup("Moor") {
            ContentView()
                .environmentObject(list)
                .frame(minWidth: 720, minHeight: 420)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection") { list.addConnectionRequested = true }
                    .keyboardShortcut("n", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
        }
    }
}

struct SettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Settings").font(.title3)
            Text("Nothing here yet — Phase 4 will add preferences (notifications, default paths).")
                .foregroundStyle(.secondary)
        }
        .padding(40)
        .frame(minWidth: 360, minHeight: 160)
    }
}
