import SwiftUI
import MoorCore

struct ContentView: View {
    @EnvironmentObject private var viewModel: ConnectionListViewModel
    @State private var selection: UUID?

    var body: some View {
        NavigationSplitView {
            ConnectionSidebar(selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let selectedID = selection,
               let connection = viewModel.connections.first(where: { $0.id == selectedID }) {
                ConnectionDetailPlaceholder(connection: connection)
            } else {
                EmptyDetailView()
            }
        }
        .navigationTitle("Moor")
    }
}

struct ConnectionDetailPlaceholder: View {
    let connection: ServerConnection

    var body: some View {
        VStack(spacing: 12) {
            Text(connection.nickname).font(.title2)
            Text("\(connection.networkProtocol.displayName)://\(connection.host):\(connection.port)")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
