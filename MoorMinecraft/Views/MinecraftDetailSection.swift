import SwiftUI
import AppKit
import MoorCore

/// SwiftUI section rendered inside `ConnectionDetailView` for Minecraft-
/// detected servers. Shows a "Quick Access" GroupBox with one button per
/// recognized top-level folder; each button reveals that folder in Finder.
struct MinecraftDetailSection: View {
    let connection: ServerConnection
    let detection: MinecraftDetection

    private let domains = DomainManager()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            serverInfoBox
            quickAccessBox
        }
    }

    private var serverInfoBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                serverInfoRow(label: "Minecraft", value: detection.minecraftVersion ?? "Unknown")
                serverInfoRow(label: "Loader", value: detection.loaderDisplay ?? "Unknown")
                serverInfoRow(label: "Path", value: detection.rootPath, monospaced: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Server Info", systemImage: "info.circle.fill")
                .font(.headline)
        }
    }

    private func serverInfoRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .frame(width: 90, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .callout.monospaced() : .callout)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .font(.callout)
    }

    private var quickAccessBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Jump to a folder on the server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                let folders = orderedFolders
                if folders.isEmpty {
                    Text("No standard Minecraft folders recognized at the server root yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let columns = [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 8)]
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                        ForEach(folders, id: \.self) { folder in
                            QuickAccessButton(folder: folder) {
                                Task { await reveal(folder: folder) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Quick Access", systemImage: "cube.fill")
                .font(.headline)
        }
    }

    private var orderedFolders: [MinecraftDetection.MinecraftFolder] {
        // Render in a stable, user-expected order rather than set iteration order.
        // `.config` is intentionally hidden here — the Server Configs editor
        // (and its in-sheet "Reveal Folder in Finder" affordance) is the single
        // entry point for anything config-related. `.config` still lives in the
        // enum because ProtectedPathRegistry + the detector depend on it.
        MinecraftDetection.MinecraftFolder.allCases
            .filter { $0 != .config }
            .filter { detection.existingFolders.contains($0) }
    }

    private func reveal(folder: MinecraftDetection.MinecraftFolder) async {
        let absolutePath = joining(folder.rawValue, under: detection.rootPath)
        do {
            guard let url = try await domains.userVisibleURL(connectionID: connection.id, path: absolutePath) else {
                MoorLog.minecraft.error("Quick Access: no URL for \(absolutePath, privacy: .public)")
                return
            }
            await MainActor.run {
                // Highlight the folder in its parent Finder window. We'd
                // rather land inside the folder for mods/plugins/config, but
                // App Sandbox blocks every NSWorkspace path that takes a URL
                // outside our container, and the AppleScript → Finder route
                // didn't fire reliably either. Revisit when there's a
                // sandbox-friendly way.
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            MoorLog.minecraft.error(
                "Quick Access reveal failed: \(String(describing: error), privacy: .public)"
            )
        }
    }

    private func joining(_ name: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(name)" }
        return "\(trimmed)/\(name)"
    }
}

private struct QuickAccessButton: View {
    let folder: MinecraftDetection.MinecraftFolder
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: folder.systemImageName)
                    .frame(width: 20)
                    .foregroundStyle(.tint)
                Text(folder.displayName)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
