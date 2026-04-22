import SwiftUI
import AppKit
import MoorCore

struct MenuBarContent: View {
    @ObservedObject var list: ConnectionListViewModel
    let openMainWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if list.connections.isEmpty {
                emptyState
            } else {
                connectionList
            }
            Divider().padding(.vertical, 4)
            actions
        }
        .padding(.vertical, 6)
        .frame(minWidth: 240)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No connections yet").font(.headline)
            Text("Add one to see it in Finder.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var connectionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("CONNECTIONS")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            ForEach(list.connections) { connection in
                MenuBarRow(
                    connection: connection,
                    status: list.status(for: connection),
                    onReveal: {
                        Task { await list.revealInFinder(connection) }
                    }
                )
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuBarAction(title: "Open Moor", systemImage: "macwindow") {
                openMainWindow()
            }
            MenuBarAction(title: "Add Connection", systemImage: "plus") {
                openMainWindow()
                list.addConnectionRequested = true
            }
            MenuBarAction(title: "Quit Moor", systemImage: "power") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}

private struct MenuBarRow: View {
    let connection: ServerConnection
    let status: ConnectionStatus
    let onReveal: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onReveal) {
            HStack(spacing: 8) {
                ConnectionStatusDot(status: status)
                VStack(alignment: .leading, spacing: 0) {
                    Text(connection.nickname)
                    Text("\(connection.networkProtocol.displayName.lowercased())://\(connection.host)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isHovering {
                    Image(systemName: "arrow.up.forward.square")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(isHovering ? Color.accentColor.opacity(0.12) : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct MenuBarAction: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .frame(width: 18)
                    .foregroundStyle(.secondary)
                Text(title)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(isHovering ? Color.accentColor.opacity(0.12) : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
