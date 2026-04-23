import SwiftUI
import MoorCore

struct ContentView: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @State private var selection: UUID?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationSplitView {
            ConnectionSidebar(selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let selectedID = selection,
               let connection = list.connections.first(where: { $0.id == selectedID }) {
                ConnectionDetailView(connection: connection)
            } else {
                EmptyDetailView()
            }
        }
        .navigationTitle("Moor")
        .task { await list.refresh() }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { list.refreshAllStatuses() }
        }
        .onReceive(list.$pendingSelection.compactMap { $0 }) { id in
            selection = id
            list.pendingSelection = nil
        }
        .sheet(isPresented: $list.addConnectionRequested) {
            AddConnectionSheet()
                .environmentObject(list)
        }
        .sheet(item: $list.editingConnection) { connection in
            EditConnectionSheet(connection: connection)
                .environmentObject(list)
        }
    }
}
