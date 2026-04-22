import SwiftUI
import MoorCore

struct ConnectionSidebar: View {
    @EnvironmentObject private var viewModel: ConnectionListViewModel
    @Binding var selection: UUID?

    var body: some View {
        Group {
            if viewModel.connections.isEmpty {
                SidebarEmptyState()
            } else {
                List(selection: $selection) {
                    Section("Connections") {
                        ForEach(viewModel.connections) { connection in
                            ConnectionRow(connection: connection)
                                .tag(connection.id)
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    viewModel.addConnectionRequested = true
                } label: {
                    Label("Add Connection", systemImage: "plus")
                }
                .help("Add Connection (⌘N)")
            }
        }
    }
}

private struct ConnectionRow: View {
    let connection: ServerConnection

    var body: some View {
        Label {
            Text(connection.nickname)
        } icon: {
            Image(systemName: "externaldrive.connected.to.line.below")
                .foregroundStyle(.secondary)
        }
    }
}

private struct SidebarEmptyState: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.wifi")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No connections yet")
                .font(.headline)
            Text("Add a server to see it in Finder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
