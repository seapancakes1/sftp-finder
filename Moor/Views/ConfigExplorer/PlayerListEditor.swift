import SwiftUI
import MoorCore
import MoorMinecraft

/// Specialized editor for Minecraft user-list JSON files (ops.json,
/// whitelist.json, banned-players.json, banned-ips.json, usercache.json).
///
/// Replaces the generic structured/raw-text view because the vanilla
/// JSONParser flattens a root array into a single "[]" leaf, which
/// makes the built-in editor useless for these files. This view reads
/// the array-of-objects shape natively: one row per entry with the
/// fields users actually care about (player name + UUID, op level,
/// ban reason), plus a compact Add form that resolves usernames to
/// UUIDs via Mojang's public lookup API.
///
/// Every edit routes through `model.stageRawText(...)` — the
/// ConfigExplorerModel save flow then writes bytes the same way it
/// would for a raw-text save, which means advisory + backup + upload
/// all work without any changes to the save pipeline.
struct PlayerListEditor: View {
    let format: PlayerListFormat
    let filePath: String
    @State private var file: PlayerListFile
    @State private var originalSerialized: String
    let onEdit: (_ newText: String) -> Void

    // Add-form state
    @State private var newUsername: String = ""
    @State private var newIP: String = ""
    @State private var addErrorMessage: String?
    @State private var isResolvingUsername: Bool = false

    private let mojang = MojangClient()

    init(
        format: PlayerListFormat,
        filePath: String,
        initialFile: PlayerListFile,
        onEdit: @escaping (String) -> Void
    ) {
        self.format = format
        self.filePath = filePath
        self._file = State(initialValue: initialFile)
        self._originalSerialized = State(initialValue: initialFile.serialize())
        self.onEdit = onEdit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if format.isEditable {
                addForm
            }
            Divider()
            entryList
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(format.displayTitle).font(.headline)
                Text(format.helpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(file.entries.count) \(entryNoun(file.entries.count))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private var icon: String {
        switch format {
        case .ops: return "shield.lefthalf.filled"
        case .whitelist: return "person.crop.circle.badge.checkmark"
        case .bannedPlayers: return "person.crop.circle.badge.xmark"
        case .bannedIPs: return "network.badge.shield.half.filled"
        case .userCache: return "archivebox"
        }
    }

    private func entryNoun(_ count: Int) -> String {
        switch format {
        case .ops: return count == 1 ? "operator" : "operators"
        case .whitelist: return count == 1 ? "allowed player" : "allowed players"
        case .bannedPlayers: return count == 1 ? "banned player" : "banned players"
        case .bannedIPs: return count == 1 ? "banned IP" : "banned IPs"
        case .userCache: return count == 1 ? "cached player" : "cached players"
        }
    }

    // MARK: - Add form

    @ViewBuilder
    private var addForm: some View {
        switch format.primaryIdentifier {
        case .player: addPlayerForm
        case .ip: addIPForm
        }
    }

    private var addPlayerForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                TextField("Minecraft username", text: $newUsername)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .onSubmit { resolveAndAdd() }
                if isResolvingUsername {
                    ProgressView().controlSize(.small)
                }
                Button("Add") { resolveAndAdd() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newUsername.trimmingCharacters(in: .whitespaces).isEmpty || isResolvingUsername)
            }
            if let addErrorMessage {
                Text(addErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Text("Moor looks up the UUID from Mojang, so you don't need to remember it.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var addIPForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                TextField("IP address (e.g. 192.168.1.100)", text: $newIP)
                    .textFieldStyle(.roundedBorder)
                    .disableAutocorrection(true)
                    .onSubmit { addIP() }
                Button("Add") { addIP() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newIP.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let addErrorMessage {
                Text(addErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Entry list

    @ViewBuilder
    private var entryList: some View {
        if file.entries.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(file.entries) { entry in
                        entryRow(entry)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
            Text("No \(entryNoun(0)) yet.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if format.isEditable {
                Text("Use the field above to add one.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 24)
    }

    private func entryRow(_ entry: PlayerListFile.Entry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            avatarColumn(entry)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    primaryText(entry)
                        .font(.callout.weight(.medium))
                    if format == .ops, let level = entry.level {
                        levelBadge(level: level)
                    }
                }
                secondaryText(entry)
            }
            Spacer()
            if format.isEditable {
                Button {
                    removeEntry(entry)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove from \(format.displayTitle.lowercased())")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }

    private func avatarColumn(_ entry: PlayerListFile.Entry) -> some View {
        Image(systemName: format.primaryIdentifier == .ip ? "network" : "person.circle.fill")
            .font(.title2)
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
    }

    @ViewBuilder
    private func primaryText(_ entry: PlayerListFile.Entry) -> some View {
        if let ip = entry.ip {
            Text(ip).font(.callout.monospaced())
        } else if let name = entry.name {
            Text(name)
        } else {
            Text("(unnamed)").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func secondaryText(_ entry: PlayerListFile.Entry) -> some View {
        if let reason = entry.reason, !reason.isEmpty {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        } else if let uuid = entry.uuid {
            Text(uuid)
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        } else {
            EmptyView()
        }
    }

    private func levelBadge(level: Int) -> some View {
        Text("Level \(level)")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(levelColor(level)))
    }

    private func levelColor(_ level: Int) -> Color {
        switch level {
        case 4: return .red
        case 3: return .orange
        case 2: return .blue
        default: return .gray
        }
    }

    // MARK: - Mutations

    private func resolveAndAdd() {
        let username = newUsername.trimmingCharacters(in: .whitespaces)
        guard !username.isEmpty, !isResolvingUsername else { return }
        addErrorMessage = nil
        isResolvingUsername = true
        Task {
            do {
                let profile = try await mojang.lookup(username: username)
                // Reject duplicates — vanilla silently deduplicates on
                // first /op call anyway; avoid polluting the JSON.
                if file.entries.contains(where: { $0.uuid?.lowercased() == profile.uuid.lowercased() }) {
                    await MainActor.run {
                        addErrorMessage = "\(profile.name) is already in the list."
                        isResolvingUsername = false
                    }
                    return
                }
                await MainActor.run {
                    appendResolvedPlayer(profile: profile)
                    newUsername = ""
                    addErrorMessage = nil
                    isResolvingUsername = false
                }
            } catch let err as MojangClient.LookupError {
                await MainActor.run {
                    addErrorMessage = err.errorDescription
                    isResolvingUsername = false
                }
            } catch {
                await MainActor.run {
                    addErrorMessage = "Lookup failed: \(error)"
                    isResolvingUsername = false
                }
            }
        }
    }

    private func appendResolvedPlayer(profile: MojangClient.Profile) {
        var raw: [String: PlayerListFile.JSONValue] = [
            "uuid": .string(profile.uuid),
            "name": .string(profile.name)
        ]
        // Per-format required extras so vanilla doesn't reject the
        // entry. The server happily ignores unknown keys, but it
        // WILL reject a malformed op entry missing `level`.
        switch format {
        case .ops:
            raw["level"] = .int(4)
            raw["bypassesPlayerLimit"] = .bool(false)
        case .bannedPlayers:
            raw["created"] = .string(isoTimestamp())
            raw["source"] = .string("Moor")
            raw["expires"] = .string("forever")
            raw["reason"] = .string("Banned by an operator.")
        default: break
        }
        file.append(PlayerListFile.Entry(raw: raw))
        emitUpdatedText()
    }

    private func addIP() {
        let ip = newIP.trimmingCharacters(in: .whitespaces)
        guard !ip.isEmpty else { return }
        if file.entries.contains(where: { $0.ip == ip }) {
            addErrorMessage = "\(ip) is already banned."
            return
        }
        var raw: [String: PlayerListFile.JSONValue] = [
            "ip": .string(ip),
            "created": .string(isoTimestamp()),
            "source": .string("Moor"),
            "expires": .string("forever"),
            "reason": .string("Banned by an operator.")
        ]
        if format == .bannedIPs { _ = raw }
        file.append(PlayerListFile.Entry(raw: raw))
        newIP = ""
        addErrorMessage = nil
        emitUpdatedText()
    }

    private func removeEntry(_ entry: PlayerListFile.Entry) {
        file.remove(id: entry.id)
        emitUpdatedText()
    }

    /// Pushes the current state back to the explorer model. The save
    /// flow treats this as a raw-text edit — we're already emitting
    /// the exact bytes that should land on disk.
    private func emitUpdatedText() {
        let serialized = file.serialize()
        if serialized == originalSerialized {
            // Edits cancelled each other out. Clear pending edit so
            // the Save button disables again.
            onEdit(originalSerialized)
        } else {
            onEdit(serialized)
        }
    }

    private func isoTimestamp() -> String {
        // Vanilla writes `YYYY-MM-DD HH:mm:ss ±zzzz`. Match that
        // shape so the file parses cleanly after a server restart.
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }
}
