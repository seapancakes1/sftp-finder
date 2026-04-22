import SwiftUI
import MoorCore
import UniformTypeIdentifiers

struct ConnectionFormView: View {
    @ObservedObject var form: ConnectionFormModel
    @Binding var saveError: String?
    let onSave: () -> Void

    @State private var keyImporter = false

    var body: some View {
        Form {
            Section("Server") {
                TextField("Nickname", text: $form.nickname)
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
                TextField("Port", text: $form.portText)
                    .frame(maxWidth: 100)
                TextField("Default path (optional)", text: $form.defaultRemotePath)
            }

            Section("Authentication") {
                TextField("Username", text: $form.username)
                    .textContentType(.username)
                Picker("Method", selection: $form.authKind) {
                    ForEach(ConnectionFormModel.AuthKind.allCases) { k in
                        Text(k.label).tag(k)
                    }
                }
                .pickerStyle(.segmented)

                switch form.authKind {
                case .password:
                    SecureField("Password", text: $form.password)
                case .privateKey:
                    HStack {
                        Text(form.privateKeyURL?.lastPathComponent ?? "No key selected")
                            .foregroundStyle(form.privateKeyURL == nil ? .secondary : .primary)
                        Spacer()
                        Button("Choose…") { keyImporter = true }
                    }
                    SecureField("Passphrase (if any)", text: $form.passphrase)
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
                    Text("Host key: \(fp)")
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
