import SwiftUI
import MoorCore

struct ConnectionSidebar: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @Binding var selection: UUID?

    var body: some View {
        Group {
            if list.connections.isEmpty {
                SidebarEmptyState()
            } else {
                List(selection: $selection) {
                    Section("Connections") {
                        ForEach(list.connections) { connection in
                            ConnectionRow(
                                connection: connection,
                                status: list.status(for: connection)
                            )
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
                    list.addConnectionRequested = true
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
    let status: ConnectionStatus

    var body: some View {
        HStack(spacing: 8) {
            ConnectionStatusDot(status: status)
            Label {
                Text(connection.nickname)
            } icon: {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SidebarEmptyState: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @State private var showFinderTip = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.wifi")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No connections yet")
                .font(.headline)
            Text("Add a server to see it in Finder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Open Guide") { list.openOnboardingGuide() }
                    .buttonStyle(.link)
                    .font(.caption)
                Button("Don't see Moor in Finder?") { showFinderTip = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .popover(isPresented: $showFinderTip, arrowEdge: .bottom) {
                        FinderSidebarTip()
                            .padding(14)
                            .frame(width: 280)
                    }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
