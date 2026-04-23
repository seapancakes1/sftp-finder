import SwiftUI
import MoorCore
import UniformTypeIdentifiers

struct ConnectionFormView: View {
    @ObservedObject var form: ConnectionFormModel
    @Binding var saveError: String?
    let onSave: () -> Void

    @State private var keyImporter = false
    @State private var showPresetPicker = false

    var body: some View {
        formBody
            .onChange(of: form.networkProtocol) { _, new in
                // Switching away from SFTP: force password auth (private keys
                // are SSH-only). Also sync default port if the user hasn't
                // typed a custom one.
                if new != .sftp, form.authKind == .privateKey {
                    form.authKind = .password
                }
                form.syncDefaultPortOnProtocolChange()
            }
            .sheet(isPresented: $showPresetPicker) {
                PresetPickerSheet { preset in
                    form.apply(preset: preset)
                }
            }
    }

    private var hasAnyPresetProvider: Bool {
        !MoorPluginRegistry.shared.presetProviders().isEmpty
    }

    @ViewBuilder
    private var formBody: some View {
        Form {
            if hasAnyPresetProvider {
                Section {
                    Button {
                        showPresetPicker = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.grid.2x2")
                            Text("Browse Presets…")
                            Spacer()
                            if let name = form.appliedPresetName {
                                Text(name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }

            Section("Server") {
                TextField("Nickname", text: $form.nickname)
                    .autocorrectionDisabled()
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
                TextField("Port", text: $form.portText)
                    .frame(maxWidth: 100)
                TextField("Default path (optional)", text: $form.defaultRemotePath)
                    .autocorrectionDisabled()
            }

            Section("Authentication") {
                TextField("Username", text: $form.username)
                    .textContentType(.username)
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
                    SecureField("Passphrase (optional)", text: $form.passphrase)
                }

                if let helpText = form.credentialHelpText {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text(helpText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let helpURL = form.credentialHelpURL {
                            Link(destination: helpURL) {
                                HStack(spacing: 4) {
                                    Text("Open host's guide")
                                    Image(systemName: "arrow.up.right.square")
                                }
                                .font(.caption)
                            }
                        }
                    }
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
                form.privateKeyURL = url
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
