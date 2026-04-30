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
                    SidebarEmptyHints {
                        list.addConnectionRequested = true
                    }
                } else {
                    SidebarBottomBar {
                        list.addConnectionRequested = true
                    }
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
                SidebarAddButton(action: onAdd)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }
}

private struct SidebarEmptyHints: View {
    let onAdd: () -> Void
    @State private var showFinderTip = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SidebarAddButton(action: onAdd)
                HStack(spacing: 6) {
                    KeyCap("⌘")
                    KeyCap("N")
                }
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

private struct SidebarAddButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @State private var isPressed = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHovering ? Color.primary : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(isPressed ? 0.18 : (isHovering ? 0.10 : 0)))
                )
                .scaleEffect(isPressed ? 0.92 : 1.0)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .pressAction(
            onPress: { withAnimation(.easeOut(duration: 0.08)) { isPressed = true } },
            onRelease: { withAnimation(.easeOut(duration: 0.12)) { isPressed = false } }
        )
        .help("Add Connection (⌘N)")
        .accessibilityLabel("Add Connection")
    }
}

private extension View {
    func pressAction(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) -> some View {
        self.simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in onPress() }
                .onEnded { _ in onRelease() }
        )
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
        // Observing updateCheckVersion for the same reason — a just-landed
        // background update check should surface in the sidebar count.
        // Observing syncFailureVersion so a newly-recorded FPE failure
        // surfaces an orange ⚠︎ glyph here without a navigation round-trip.
        let _ = list.detectionVersion
        let _ = list.updateCheckVersion
        let _ = list.syncFailureVersion
        let failureCount = list.syncFailures(for: connection.id).count
        HStack(spacing: 8) {
            ConnectionStatusDot(status: status, isSelected: isSelected)
            Label {
                Text(connection.nickname)
            } icon: {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if failureCount > 0 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("\(failureCount) sync issue\(failureCount == 1 ? "" : "s") — open this server for details")
                    .accessibilityLabel("\(failureCount) sync issue\(failureCount == 1 ? "" : "s")")
            }
            if let snapshot = list.modUpdateSnapshot(for: connection.id), snapshot.updateCount > 0 {
                updateCountBadge(snapshot.updateCount)
            }
            if let badge = firstBadge {
                Image(systemName: badge.iconSystemName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(badge.accessibilityLabel ?? badge.label)
                    .accessibilityLabel(badge.accessibilityLabel ?? badge.label)
            }
        }
    }

    /// Small blue pill showing the number of mods with updates
    /// available. Hover text names them by count so the user knows
    /// what the dot means the first time they see it.
    private func updateCountBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.blue))
            .help("\(count) mod update\(count == 1 ? "" : "s") available from Modrinth")
            .accessibilityLabel("\(count) mod update\(count == 1 ? "" : "s") available")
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
