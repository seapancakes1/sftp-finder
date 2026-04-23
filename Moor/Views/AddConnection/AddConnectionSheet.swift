import SwiftUI
import MoorCore

struct AddConnectionSheet: View {
    enum Step: Equatable {
        case chooseMethod
        case pasteURL
        case form
    }

    @EnvironmentObject private var list: ConnectionListViewModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var form = ConnectionFormModel()
    @State private var step: Step = .chooseMethod
    @State private var urlText: String = ""
    @State private var urlError: String?
    @State private var saveError: String?
    @FocusState private var urlFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .padding(20)
        }
        .frame(minWidth: 480, minHeight: 360)
    }

    private var header: some View {
        HStack {
            if step != .chooseMethod {
                Button(action: back) {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
            }
            Spacer()
            Text("Add Connection").font(.headline)
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .chooseMethod: methodPicker
        case .pasteURL: urlPaste
        case .form: ConnectionFormView(form: form, saveError: $saveError, onSave: save)
        }
    }

    private var methodPicker: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("How would you like to add this connection?")
                .font(.title3)
            HStack(spacing: 12) {
                methodTile(title: "Paste a URL",
                           subtitle: "sftp://user@host",
                           systemImage: "link") {
                    step = .pasteURL
                }
                methodTile(title: "Enter manually",
                           subtitle: "Fill in each field",
                           systemImage: "square.and.pencil") {
                    step = .form
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func methodTile(title: String, subtitle: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: systemImage).font(.largeTitle)
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 180, height: 140)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.tertiary))
    }

    private var urlPaste: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paste the server URL").font(.title3)
            Text("Example: sftp://alice@example.com:2222/srv/www")
                .font(.caption).foregroundStyle(.secondary)
            TextField("sftp://user@host", text: $urlText)
                .textFieldStyle(.roundedBorder)
                .focused($urlFieldFocused)
                .onSubmit(applyURL)
            if let urlError {
                Text(urlError).font(.callout).foregroundStyle(.red)
            }
            Spacer()
            HStack {
                Spacer()
                Button("Continue", action: applyURL)
                    .keyboardShortcut(.defaultAction)
                    .disabled(urlText.isEmpty)
            }
        }
        .onAppear { urlFieldFocused = true }
    }

    private func applyURL() {
        urlError = nil
        guard let parsed = ConnectionURLParser.parse(urlText) else {
            urlError = "Couldn't read that URL. Try sftp://user@host:port/path."
            return
        }
        form.apply(parsed: parsed)
        if form.nickname.isEmpty {
            form.nickname = parsed.host
        }
        step = .form
    }

    private func back() {
        switch step {
        case .chooseMethod: break
        case .pasteURL: step = .chooseMethod
        case .form: step = .chooseMethod
        }
    }

    private func save() {
        saveError = nil
        Task {
            do {
                let connection = form.buildConnection()
                let password: String? = form.authKind == .password ? form.password : nil
                let passphrase: String? = {
                    if form.authKind == .privateKey && !form.passphrase.isEmpty && form.passphrase != "••••••" {
                        return form.passphrase
                    }
                    return nil
                }()
                try await list.add(connection, password: password, passphrase: passphrase)
                list.pendingSelection = connection.id
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}
