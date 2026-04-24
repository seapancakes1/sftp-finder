import SwiftUI
import UniformTypeIdentifiers
import MoorCore

/// Persistent drop affordance shown on a connection's detail view when an
/// enabled plugin can handle file drops AND that plugin wants to surface
/// itself via a detail-section badge (a rough proxy for "this connection
/// matches the plugin's domain"). Accepts drops directly and also offers a
/// "Choose File…" button so the affordance works without drag-and-drop.
struct ConnectionDropZone: View {
    let connection: ServerConnection
    @EnvironmentObject private var list: ConnectionListViewModel
    @State private var isHovering = false
    @State private var showFilePicker = false

    var body: some View {
        // Re-evaluate on detection change so the zone appears/disappears
        // when the underlying badge comes and goes.
        let _ = list.detectionVersion
        if shouldRender {
            content
                .onDrop(of: [.fileURL], isTargeted: $isHovering) { providers in
                    handleDrop(providers: providers)
                }
                .fileImporter(
                    isPresented: $showFilePicker,
                    allowedContentTypes: allowedContentTypes,
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result, !urls.isEmpty {
                        list.handleDrop(urls, onto: connection)
                    }
                }
        }
    }

    private var content: some View {
        VStack(spacing: 8) {
            Image(systemName: isHovering ? "shippingbox.and.arrow.backward.fill" : "shippingbox.and.arrow.backward")
                .font(.title2)
                .foregroundStyle(isHovering ? Color.accentColor : Color.secondary)
            Text("Drop a .mrpack modpack or individual .jar mods here")
                .font(.callout)
                .foregroundStyle(isHovering ? .primary : .secondary)
            Button("Choose File…") {
                showFilePicker = true
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovering ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isHovering ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 1.2, dash: [5])
                )
        )
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }

    // MARK: - Gating

    private var shouldRender: Bool {
        let registry = MoorPluginRegistry.shared
        guard !registry.connectionDropHandlers().isEmpty else { return false }
        // Only show for connections where a plugin has claimed the badge —
        // avoids cluttering non-matching connections with an affordance they
        // don't need.
        for provider in registry.detailSectionProviders() {
            if provider.badge(for: connection) != nil { return true }
        }
        return false
    }

    private var allowedContentTypes: [UTType] {
        var types: [UTType] = []
        if let mrpack = UTType(filenameExtension: "mrpack") { types.append(mrpack) }
        if let jar = UTType(filenameExtension: "jar") { types.append(jar) }
        types.append(.zip)
        types.append(.folder)
        return types.isEmpty ? [.item] : types
    }

    // MARK: - Drop

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { urls.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            list.handleDrop(urls, onto: connection)
        }
        return !providers.isEmpty
    }
}
