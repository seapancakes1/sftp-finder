import SwiftUI
import MoorCore

/// Modal sheet listing every `ConnectionPreset` contributed by enabled
/// plugins. Search filters across name and category. Selecting a preset
/// invokes `onSelect` and dismisses.
struct PresetPickerSheet: View {
    let onSelect: (ConnectionPreset) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private var allPresets: [ConnectionPreset] {
        MoorPluginRegistry.shared.presetProviders().flatMap { $0.presets() }
    }

    private var filtered: [ConnectionPreset] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return allPresets }
        return allPresets.filter {
            $0.name.lowercased().contains(trimmed) ||
            $0.category.lowercased().contains(trimmed)
        }
    }

    private var verifiedByCategory: [(String, [ConnectionPreset])] {
        groupByCategory(filtered.filter(\.verified))
    }

    private var unverified: [ConnectionPreset] {
        filtered.filter { !$0.verified }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
        }
        .frame(width: 540, height: 460)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.2x2")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Connection Presets")
                    .font(.headline)
                Text("Pick a template to pre-fill protocol, port, and default path.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        if allPresets.isEmpty {
            emptyState
        } else {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search presets…", text: $query)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(verifiedByCategory, id: \.0) { category, presets in
                            section(title: category, presets: presets)
                        }
                        if !unverified.isEmpty {
                            section(
                                title: "Needs Verification",
                                footer: "Host docs were ambiguous when this preset shipped — double-check the port and path in the host's panel before saving.",
                                presets: unverified
                            )
                        }
                        if filtered.isEmpty {
                            noMatchesState
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    @ViewBuilder
    private func section(
        title: String,
        footer: String? = nil,
        presets: [ConnectionPreset]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
            let columns = [GridItem(.adaptive(minimum: 220, maximum: 260), spacing: 12)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(presets) { preset in
                    PresetTile(preset: preset) {
                        onSelect(preset)
                        dismiss()
                    }
                }
            }
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.title)
                .foregroundStyle(.tertiary)
            Text("No presets available")
                .font(.headline)
            Text("Enable a plugin in Settings → Plugins to see presets here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var noMatchesState: some View {
        VStack(spacing: 6) {
            Text("No matches")
                .font(.headline)
            Text("Try a different search term.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private func groupByCategory(_ presets: [ConnectionPreset]) -> [(String, [ConnectionPreset])] {
        var order: [String] = []
        var buckets: [String: [ConnectionPreset]] = [:]
        for preset in presets {
            if buckets[preset.category] == nil { order.append(preset.category) }
            buckets[preset.category, default: []].append(preset)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }
}

private struct PresetTile: View {
    let preset: ConnectionPreset
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: preset.iconSystemName)
                    .font(.title2)
                    .frame(width: 28, height: 28)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.name)
                        .font(.body)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text("\(preset.defaultProtocol.displayName) · Port \(preset.defaultPort)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
