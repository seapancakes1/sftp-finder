import SwiftUI
import MoorCore
import UniformTypeIdentifiers

struct ConnectionFormView: View {
    @ObservedObject var form: ConnectionFormModel
    @Binding var saveError: String?
    let onSave: () -> Void
    /// Only populated in the Edit flow — there's no `ServerConnection` yet
    /// in the Add flow, so the "Set Minecraft folder…" section hides
    /// itself when this is `nil`.
    var onSetMinecraftFolder: (() -> Void)? = nil

    @State private var keyImporter = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case nickname, host, port, defaultPath, username, password, passphrase
    }

    var body: some View {
        formBody
            .onAppear {
                // Focus the first empty field so the insertion point is
                // visible and the user can start typing immediately. If
                // the form was pre-filled from a pasted URL, jump to the
                // first still-empty field instead of stomping on it.
                focusedField = firstEmptyField()
            }
            .onChange(of: form.networkProtocol) { _, new in
                // Switching away from SFTP: force password auth (private keys
                // are SSH-only). Also sync default port if the user hasn't
                // typed a custom one.
                if new != .sftp, form.authKind == .privateKey {
                    form.authKind = .password
                }
                form.syncDefaultPortOnProtocolChange()
            }
    }

    @ViewBuilder
    private var formBody: some View {
        Form {
            Section("Server") {
                TextField("Nickname", text: $form.nickname)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .nickname)
                HStack {
                    Picker("Protocol", selection: $form.networkProtocol) {
                        ForEach(NetworkProtocol.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                TextField("Host", text: $form.host)
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .host)
                TextField("Port", text: $form.portText)
                    .frame(maxWidth: 100)
                    .focused($focusedField, equals: .port)
                TextField("Default path (optional)", text: $form.defaultRemotePath)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .defaultPath)
                Picker("Show in Finder", selection: $form.finderPresentation) {
                    Text("Inside the Moor folder").tag(FinderPresentation.umbrella)
                    Text("As its own location").tag(FinderPresentation.ownLocation)
                }
                .help("Its own location puts this server directly in Finder's sidebar, under Locations.")
            }

            Section("Authentication") {
                TextField("Username", text: $form.username)
                    .textContentType(.username)
                    .focused($focusedField, equals: .username)
                // Private-key auth is SSH-only. FTP/FTPS get a password-only picker
                // (hidden when that's the only option, so the field doesn't
                // look like a control the user needs to interact with).
                if form.networkProtocol == .sftp {
                    Picker("Method", selection: $form.authKind) {
                        ForEach(ConnectionFormModel.AuthKind.allCases) { k in
                            Text(k.label).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                switch form.authKind {
                case .password:
                    SecureField("Password", text: $form.password)
                        .focused($focusedField, equals: .password)
                case .privateKey:
                    Button { keyImporter = true } label: {
                        HStack {
                            Text(form.privateKeyURL?.lastPathComponent ?? "No key selected")
                                .foregroundStyle(form.privateKeyURL == nil ? .secondary : .primary)
                            Spacer()
                            Text("Choose…").foregroundStyle(.tint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let error = form.keyImportError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    } else if form.needsKeyReimport && form.privateKeyURL != nil {
                        Text("Choose this key again so Finder can sign in. Moor now keeps a copy of the key in your Keychain.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    SecureField("Passphrase (optional)", text: $form.passphrase)
                        .focused($focusedField, equals: .passphrase)
                }
            }

            Section {
                HStack(spacing: 12) {
                    Button("Test Connection") {
                        Task { await form.testConnection() }
                    }
                    .disabled(!form.isComplete || form.testState == .testing)
                    testBadge
                }
            } footer: {
                if case .success(let fp) = form.testState {
                    Text(fp)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else if case .failure(let msg) = form.testState {
                    Text(msg).font(.caption).foregroundStyle(.red)
                } else {
                    EmptyView()
                }
            }

            if let onSetMinecraftFolder {
                Section("Minecraft") {
                    Button {
                        onSetMinecraftFolder()
                    } label: {
                        HStack {
                            Label("Set Minecraft folder…", systemImage: "folder.badge.gearshape")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Point Moor at your Minecraft server folder yourself. Handy when your server sits several folders deep or lives in an unusual spot.")
                }
            }

            if let saveError {
                Section {
                    Text(saveError).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.isComplete)
            }
        }
        .fileImporter(
            isPresented: $keyImporter,
            allowedContentTypes: [.data, .text],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                form.importKey(from: url)
            }
        }
        .hostKeyMismatchAlert(
            Binding(
                get: {
                    guard let mismatch = form.hostKeyMismatch else { return nil }
                    return .init(expected: mismatch.expected, actualDisplay: mismatch.actual.display)
                },
                set: { if $0 == nil { form.hostKeyMismatch = nil } }
            ),
            onAccept: { await form.acceptHostKeyChange() }
        )
    }

    private func firstEmptyField() -> Field {
        if form.nickname.isEmpty { return .nickname }
        if form.host.isEmpty { return .host }
        if form.username.isEmpty { return .username }
        if form.authKind == .password, form.password.isEmpty { return .password }
        return .nickname
    }

    @ViewBuilder
    private var testBadge: some View {
        switch form.testState {
        case .idle: EmptyView()
        case .testing:
            ProgressView().controlSize(.small)
        case .success:
            Label("Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failure:
            Label("Failed", systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
        }
    }
}
