import SwiftUI
import AppKit
import MoorCore
import MoorMinecraft

/// The Config Explorer sheet. Left pane = tree of discovered files;
/// right pane = typed-table editor (or raw-text editor for unparseable
/// files). Footer carries the Save / Cancel affordances + edit-count
/// summary.
struct ConfigExplorerSheet: View {
    @ObservedObject var model: ConfigExplorerModel
    let onDismiss: () -> Void

    @State private var selection: ConfigFileRef.ID?
    @State private var searchText: String = ""
    @State private var showRawTab: Bool = false
    @State private var rawBuffer: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 880, height: 620)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "slider.horizontal.3")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleString)
                    .font(.title3.weight(.semibold))
                Text(model.connection.nickname)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await revealConfigFolder() }
            } label: {
                Label("Reveal Folder in Finder", systemImage: "folder")
            }
            .controlSize(.small)
            .help("Open the server's config/ folder in Finder.")
        }
        .padding(16)
    }

    /// Highlights the server's `config/` folder in Finder. Mirrors the
    /// pattern used by `MinecraftDetailSection.reveal(folder:)` — App
    /// Sandbox forces `activateFileViewerSelecting` (select in parent)
    /// rather than actually opening the folder.
    @MainActor
    private func revealConfigFolder() async {
        let detection = PluginStateStore().read(
            MinecraftDetection.self,
            pluginID: MoorMinecraftPlugin.pluginID,
            connectionID: model.connection.id
        )
        guard let detection else { return }
        let configPath = joinPath("config", under: detection.rootPath)
        do {
            guard let url = try await DomainManager().userVisibleURL(
                connectionID: model.connection.id,
                path: configPath
            ) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            // Best-effort — if the file provider can't resolve a URL,
            // swallow silently (user can still fall back to the editor).
        }
    }

    private func joinPath(_ name: String, under root: String) -> String {
        let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
        if trimmed.isEmpty { return "/\(name)" }
        return "\(trimmed)/\(name)"
    }

    private var titleString: String {
        switch model.phase {
        case .loadingTree: return "Loading configs…"
        case .loadFailed: return "Couldn't load configs"
        case .saveFailed: return "Save failed"
        case .saving: return "Saving…"
        default: return "Server Configs"
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loadingTree:
            loadingView("Discovering config files…")
        case .loadFailed(let message):
            errorView(title: "Couldn't load configs", message: message)
        case .loadingFile(let path):
            loadingView("Loading \((path as NSString).lastPathComponent)…")
        case .saving(let step):
            savingView(step: step)
        case .saveFailed(let message):
            errorView(title: "Save failed", message: message)
        case .browsing:
            browsingSplit
        }
    }

    private func loadingView(_ label: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.large)
            Text(label).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func savingView(step: ConfigExplorerModel.SaveStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(savingLabel(step)).font(.subheadline.weight(.medium))
            }
            Spacer()
        }
        .padding(16)
    }

    private func savingLabel(_ step: ConfigExplorerModel.SaveStep) -> String {
        switch step {
        case .backingUp: return "Backing up original files…"
        case .uploading: return "Writing changes to server…"
        case .rotating: return "Trimming old backups…"
        case .refreshing: return "Refreshing Finder…"
        }
    }

    private func errorView(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
            Text(message).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
    }

    // MARK: - Browsing split

    private var browsingSplit: some View {
        HStack(spacing: 0) {
            treePane
                .frame(width: 260)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            rightPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Left: tree

    @ViewBuilder
    private var treePane: some View {
        List(selection: $selection) {
            if !model.tree.serverFiles.isEmpty {
                Section("Server") {
                    ForEach(model.tree.serverFiles) { ref in
                        fileRow(ref).tag(ref.id)
                    }
                }
            }
            if !model.tree.plugins.isEmpty {
                Section("Plugins") {
                    ForEach(model.tree.plugins) { bucket in
                        DisclosureGroup(bucket.pluginName) {
                            ForEach(bucket.files) { ref in
                                fileRow(ref).tag(ref.id)
                            }
                        }
                    }
                }
            }
            if !model.tree.modConfigs.isEmpty {
                Section("Mods (config/)") {
                    ForEach(model.tree.modConfigs) { ref in
                        fileRow(ref).tag(ref.id)
                    }
                }
            }
            if model.tree.isEmpty {
                Text("No config files found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .onChange(of: selection) { _, newSelection in
            guard let id = newSelection,
                  let ref = allRefs.first(where: { $0.id == id })
            else { return }
            if id == model.openFile?.path { return }
            searchText = ""
            showRawTab = ref.format == .unknown
            rawBuffer = ""
            model.openFile(ref)
        }
    }

    private func fileRow(_ ref: ConfigFileRef) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon(for: ref.format))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(ref.displayName)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if model.pendingEdits[ref.path] != nil {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            }
        }
    }

    private func icon(for format: ConfigFormat) -> String {
        switch format {
        case .javaProperties: return "doc.text"
        case .yaml: return "text.alignleft"
        case .toml: return "tablecells"
        case .json, .json5: return "curlybraces"
        case .unknown: return "questionmark.square"
        }
    }

    private var allRefs: [ConfigFileRef] {
        model.tree.serverFiles
            + model.tree.plugins.flatMap(\.files)
            + model.tree.modConfigs
    }

    // MARK: - Right: editor

    @ViewBuilder
    private var rightPane: some View {
        if let file = model.openFile {
            VStack(alignment: .leading, spacing: 0) {
                filePaneHeader(file: file)
                Divider()
                if isEulaFile(file.path) {
                    eulaCallout(file: file)
                }
                editorBody(file: file)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "text.alignleft")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text("Pick a config file from the list")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("Server-level files, plugin configs, and mod configs are all listed on the left.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filePaneHeader(file: ConfigFile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon(for: file.format))
                Text((file.path as NSString).lastPathComponent)
                    .font(.body.weight(.semibold))
                Text(file.format.rawValue)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color(nsColor: .separatorColor).opacity(0.5)))
                Spacer()
                if file.format != .unknown {
                    Picker("", selection: $showRawTab) {
                        Text("Structured").tag(false)
                        Text("Raw text").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 200)
                }
            }
            Text(file.path)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            if !file.parseWarnings.isEmpty {
                ForEach(file.parseWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            if file.format != .unknown, !showRawTab {
                searchField
            }
        }
        .padding(12)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
            TextField("Search keys or values…", text: $searchText)
                .textFieldStyle(.plain)
                .disableAutocorrection(true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func editorBody(file: ConfigFile) -> some View {
        Group {
            if showRawTab || file.format == .unknown {
                rawTextEditor(file: file)
            } else if let playerList = model.openPlayerList,
                      let format = PlayerListFormat.forFilename(file.path),
                      file.path == model.openFile?.path {
                PlayerListEditor(
                    format: format,
                    filePath: file.path,
                    initialFile: playerList,
                    onEdit: { newText in
                        model.stageRawText(filePath: file.path, newText: newText)
                    }
                )
                .id(file.path)
            } else {
                structuredEditor(file: file)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func structuredEditor(file: ConfigFile) -> some View {
        let filtered = entriesMatchingSearch(file.entries)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(filtered, id: \.displayKey) { entry in
                    ConfigKeyRowView(
                        filename: (file.path as NSString).lastPathComponent,
                        entry: entry,
                        currentValue: currentValue(for: entry, in: file),
                        isEdited: model.pendingEdits[file.path]?[entry.displayKey] != nil,
                        onEdit: { newValue in
                            model.stageEdit(
                                filePath: file.path,
                                displayKey: entry.displayKey,
                                value: newValue
                            )
                        },
                        onRevert: {
                            model.clearEdit(
                                filePath: file.path,
                                displayKey: entry.displayKey
                            )
                        }
                    )
                }
                if filtered.isEmpty {
                    Text(file.entries.isEmpty
                         ? "No structured keys parsed. Switch to Raw text to view the file."
                         : "No matches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 20)
                }
            }
        }
    }

    private func entriesMatchingSearch(_ entries: [ConfigEntry]) -> [ConfigEntry] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.displayKey.lowercased().contains(query)
                || $0.value.displayString.lowercased().contains(query)
        }
    }

    private func currentValue(for entry: ConfigEntry, in file: ConfigFile) -> ConfigValue {
        if let override = model.pendingEdits[file.path]?[entry.displayKey] {
            return override
        }
        return entry.value
    }

    // MARK: - Raw text

    private func rawTextEditor(file: ConfigFile) -> some View {
        let binding = Binding<String>(
            get: {
                if let edit = model.pendingEdits[file.path]?[ConfigExplorerModel.rawTextPseudoKey],
                   case .string(let s) = edit {
                    return s
                }
                if !rawBuffer.isEmpty { return rawBuffer }
                return file.rawText
            },
            set: { newValue in
                rawBuffer = newValue
                model.stageRawText(filePath: file.path, newText: newValue)
            }
        )
        return ConfigRawTextEditor(
            text: binding,
            format: file.format.rawValue
        )
    }

    // MARK: - EULA callout

    private func isEulaFile(_ path: String) -> Bool {
        (path as NSString).lastPathComponent.lowercased() == "eula.txt"
    }

    private func eulaCallout(file: ConfigFile) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("eula.txt is legally meaningful").font(.caption.weight(.semibold))
                Text("Setting `eula=true` confirms you've read the Minecraft EULA. Do this only if you have.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.1)))
        .padding(.horizontal, 12).padding(.top, 10)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if let summary = model.lastSaveSummary {
                VStack(alignment: .leading, spacing: 4) {
                    if summary.fileCount > 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            Text("Saved \(summary.fileCount) file\(summary.fileCount == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(summary.failures) { failure in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            Text("Not saved: \((failure.path as NSString).lastPathComponent). \(failure.reason)")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            Spacer()
            Button("Close") { onDismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save Changes") { model.commitSave() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.hasPendingEdits)
        }
        .padding(12)
    }
}
