import SwiftUI
import MoorCore
import MoorMinecraft

struct ManualMCFolderSheet: View {
    // Owned by the sheet: created once per presentation. With
    // @ObservedObject and the model built inline in `.sheet`, every parent
    // re-render made a fresh model and reset the flow mid-way.
    @StateObject private var model: ManualMCFolderModel
    let onDismiss: () -> Void

    init(model: @autoclosure @escaping () -> ManualMCFolderModel, onDismiss: @escaping () -> Void) {
        _model = StateObject(wrappedValue: model())
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            body_
            Divider()
            footer
        }
        .frame(width: 520)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder.badge.gearshape")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Set Minecraft folder").font(.title3.weight(.semibold))
                Text(model.connection.nickname).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    @ViewBuilder
    private var body_: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter the full path to your Minecraft server folder on this connection. Handy when your server sits three or more folders deep, or lives in an unusual spot where Moor can't find it automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("/home/container/minecraft", text: $model.path)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(isBusy)
                Button("Verify") { model.verify() }
                    .disabled(model.path.trimmingCharacters(in: .whitespaces).isEmpty || isBusy)
            }

            statusArea
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    @ViewBuilder
    private var statusArea: some View {
        switch model.phase {
        case .idle:
            Text("Click Verify to check the path before saving.")
                .font(.caption).foregroundStyle(.secondary)
        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Verifying…").font(.caption).foregroundStyle(.secondary)
            }
        case .verified(let detection):
            VStack(alignment: .leading, spacing: 4) {
                Label("Looks like a Minecraft server.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
                Text("Engine: \(detection.engine?.displayName ?? "Unknown") · \(detection.existingFolders.count) standard folder\(detection.existingFolders.count == 1 ? "" : "s") found")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .noSignals(let target):
            VStack(alignment: .leading, spacing: 4) {
                Label("No Minecraft signals at this path.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                Text("\(target) exists, but none of the usual Minecraft folders (mods, plugins, world, config) or files (server.properties, eula.txt) are here yet. You can still save. Moor will remember the path and Quick Access will fill in as folders appear.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.caption)
        case .saved:
            Label("Saved. Moor will use this path from now on.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
        }
    }

    private var footer: some View {
        HStack {
            if case .saved = model.phase {
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") {
                    model.cancelActive()
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(saveLabel) { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSave)
            }
        }
        .padding(16)
    }

    private var saveLabel: String {
        if case .noSignals = model.phase { return "Pin anyway" }
        return "Save"
    }

    private var isBusy: Bool {
        if case .verifying = model.phase { return true }
        return false
    }
}
