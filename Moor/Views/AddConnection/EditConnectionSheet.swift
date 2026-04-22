import SwiftUI
import MoorCore

struct EditConnectionSheet: View {
    @EnvironmentObject private var list: ConnectionListViewModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var form: ConnectionFormModel
    @State private var saveError: String?
    private let original: ServerConnection

    init(connection: ServerConnection) {
        self.original = connection
        self._form = StateObject(wrappedValue: ConnectionFormModel(existing: connection))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Text("Edit Connection").font(.headline)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ConnectionFormView(form: form, saveError: $saveError, onSave: save)
                .padding(20)
        }
        .frame(minWidth: 480, minHeight: 420)
    }

    private func save() {
        saveError = nil
        Task {
            do {
                let updated = form.buildConnection()
                let password: String? = form.authKind == .password && !form.password.isEmpty ? form.password : nil
                let passphrase: String? = (form.authKind == .privateKey && !form.passphrase.isEmpty && form.passphrase != "••••••") ? form.passphrase : nil
                try await list.update(updated, password: password, passphrase: passphrase)
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}
