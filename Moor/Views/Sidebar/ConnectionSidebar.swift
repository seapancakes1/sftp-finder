import SwiftUI
import MoorCore

struct ConnectionSidebar: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @Binding var selection: UUID?

    var body: some View {
        List(selection: $selection) {
            Section("Connections") {
                if list.connections.isEmpty {
                    Divider()
                        .listRowInsets(EdgeInsets(top: -8, leading: 10, bottom: 0, trailing: 10))
                        .listRowSeparator(.hidden)
                        .selectionDisabled()
                } else {
                    ForEach(list.connections) { connection in
                        ConnectionRow(
                            connection: connection,
                            status: list.status(for: connection),
                            isSelected: selection == connection.id
                        )
                        .tag(connection.id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if list.connections.isEmpty {
                    SidebarEmptyHints()
                }
                SidebarBottomBar {
                    list.addConnectionRequested = true
                }
            }
        }
    }
}

private struct SidebarBottomBar: View {
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Add Connection (⌘N)")
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }
}

private struct SidebarEmptyHints: View {
    @State private var showFinderTip = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                KeyCap("⌘")
                KeyCap("N")
                Text("Add a server")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Button("Not seeing Moor in Finder?") { showFinderTip = true }
                .buttonStyle(.link)
                .font(.caption)
                .popover(isPresented: $showFinderTip, arrowEdge: .trailing) {
                    FinderSidebarTip()
                        .padding(14)
                        .frame(width: 280)
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct KeyCap: View {
    let label: String

    init(_ label: String) { self.label = label }

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .frame(minWidth: 18, minHeight: 18)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.secondary.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.5)
            )
    }
}

private struct ConnectionRow: View {
    let connection: ServerConnection
    let status: ConnectionStatus
    let isSelected: Bool
    @EnvironmentObject private var list: ConnectionListViewModel

    var body: some View {
        // Observing detectionVersion so a newly detected server immediately
        // gets its sidebar badge without needing a navigation round-trip.
        let _ = list.detectionVersion
        HStack(spacing: 8) {
            ConnectionStatusDot(status: status, isSelected: isSelected)
            Label {
                Text(connection.nickname)
            } icon: {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let badge = firstBadge {
                Image(systemName: badge.iconSystemName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(badge.accessibilityLabel ?? badge.label)
                    .accessibilityLabel(badge.accessibilityLabel ?? badge.label)
            }
        }
    }

    @MainActor
    private var firstBadge: PluginDetailBadge? {
        for provider in MoorPluginRegistry.shared.detailSectionProviders() {
            if let badge = provider.badge(for: connection) {
                return badge
            }
        }
        return nil
    }
}
