import SwiftUI
import MoorCore

@main
struct MoorApp: App {
    @StateObject private var viewModel = ConnectionListViewModel()

    var body: some Scene {
        WindowGroup("Moor") {
            ContentView()
                .environmentObject(viewModel)
                .frame(minWidth: 720, minHeight: 420)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection") { viewModel.addConnectionRequested = true }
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
        Text("Settings")
            .font(.title3)
            .padding(40)
    }
}
