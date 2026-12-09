import SwiftUI
import MoorCore
import MoorMinecraft

/// Renders one key → value row in the Config Explorer's right pane.
/// Branches on whether the key is in the bundled catalog: cataloged keys
/// get a typed editor + help text + wiki link; unknown keys fall back
/// to a format-native editor with no help.
struct ConfigKeyRowView: View {
    let filename: String
    let entry: ConfigEntry
    /// Current effective value: the staged edit if the user has one,
    /// otherwise the parsed source value.
    let currentValue: ConfigValue
    /// Has the user edited this key relative to the source?
    let isEdited: Bool
    let onEdit: (ConfigValue) -> Void
    let onRevert: () -> Void

    private var catalogEntry: ConfigCatalog.Entry? {
        ConfigCatalog.shared.entry(forFilename: filename, key: entry.displayKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.displayKey)
                    .font(.callout.monospaced())
                    .foregroundStyle(isEdited ? Color.accentColor : .primary)
                if isEdited {
                    Text("edited")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor))
                }
                if catalogEntry?.restartRequired == true {
                    Label("restart", systemImage: "arrow.triangle.2.circlepath")
                        .labelStyle(.titleAndIcon)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Spacer()
                if isEdited {
                    Button("Revert", action: onRevert)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            if entry.isEditable {
                editor
            } else {
                readOnlyValue
            }
            if let help = catalogEntry?.help {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "info.circle").font(.caption2).foregroundStyle(.secondary)
                    Text(help).font(.caption).foregroundStyle(.secondary)
                    if let url = catalogEntry?.wikiLink {
                        Link(destination: url) {
                            HStack(spacing: 2) {
                                Text("docs").font(.caption)
                                Image(systemName: "arrow.up.right.square").font(.caption2)
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isEdited ? Color.accentColor.opacity(0.08) : Color.clear)
        )
    }

    // MARK: - Read-only

    /// Shown instead of an editor for entries the parser can't round-trip
    /// safely (inline lists/maps, block scalars, duplicate keys, ...).
    private var readOnlyValue: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.value.displayString)
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(4)
            Label(entry.readOnlyReason ?? "Read-only", systemImage: "lock.fill")
                .labelStyle(.titleAndIcon)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Editor dispatch

    @ViewBuilder
    private var editor: some View {
        // Typed catalog entries win; fall back to format-native editors
        // based on the value's current type.
        if let cataloged = catalogEntry {
            catalogEditor(cataloged)
        } else {
            fallbackEditor
        }
    }

    @ViewBuilder
    private func catalogEditor(_ cataloged: ConfigCatalog.Entry) -> some View {
        switch cataloged.kind {
        case .bool:
            boolEditor
        case .int:
            intEditor
        case .double:
            doubleEditor
        case .string:
            stringEditor(multiline: false)
        case .multiline, .motd:
            stringEditor(multiline: true)
        case .enumeration:
            enumEditor(values: cataloged.enumValues ?? [])
        }
    }

    @ViewBuilder
    private var fallbackEditor: some View {
        switch currentValue {
        case .bool: boolEditor
        case .int: intEditor
        case .double: doubleEditor
        case .string: stringEditor(multiline: false)
        case .null, .array, .table:
            TextField("value", text: Binding(
                get: { currentValue.displayString },
                set: { onEdit(.string($0)) }
            ))
            .textFieldStyle(.roundedBorder)
            .disableAutocorrection(true)
        }
    }

    // MARK: - Individual editors

    private var boolEditor: some View {
        Toggle(isOn: Binding(
            get: {
                if case .bool(let b) = currentValue { return b }
                return false
            },
            set: { onEdit(.bool($0)) }
        )) {
            EmptyView()
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private var intEditor: some View {
        TextField("value", value: Binding(
            get: {
                if case .int(let n) = currentValue { return n }
                if case .double(let d) = currentValue { return Int64(d) }
                if case .string(let s) = currentValue, let n = Int64(s) { return n }
                return Int64(0)
            },
            set: { onEdit(.int($0)) }
        ), format: .number)
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: 140)
    }

    private var doubleEditor: some View {
        TextField("value", value: Binding(
            get: {
                if case .double(let d) = currentValue { return d }
                if case .int(let n) = currentValue { return Double(n) }
                return 0.0
            },
            set: { onEdit(.double($0)) }
        ), format: .number)
        .textFieldStyle(.roundedBorder)
        .frame(maxWidth: 140)
    }

    private func stringEditor(multiline: Bool) -> some View {
        let binding = Binding<String>(
            get: {
                if case .string(let s) = currentValue { return s }
                return currentValue.displayString
            },
            set: { onEdit(.string($0)) }
        )
        return Group {
            if multiline {
                TextEditor(text: binding)
                    .font(.callout)
                    .frame(minHeight: 56, maxHeight: 120)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
            } else {
                TextField("value", text: binding)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
            }
        }
    }

    private func enumEditor(values: [String]) -> some View {
        let binding = Binding<String>(
            get: {
                if case .string(let s) = currentValue { return s }
                if case .int(let n) = currentValue { return String(n) }
                return currentValue.displayString
            },
            set: { onEdit(.string($0)) }
        )
        return Group {
            if values.count <= 4 {
                Picker("", selection: binding) {
                    ForEach(values, id: \.self) { v in Text(v).tag(v) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } else {
                Picker("", selection: binding) {
                    ForEach(values, id: \.self) { v in Text(v).tag(v) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
        }
    }
}
