import SwiftUI
import MoorCore
import MoorMinecraft

struct ManualMCFolderSheet: View {
    @ObservedObject var model: ManualMCFolderModel
    let onDismiss: () -> Void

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
            Text("Enter the absolute path to your Minecraft server root on this connection. Useful when auto-detection can't find it — e.g. the server is three-or-more folders deep, or in a non-standard location.")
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
                Text("\(target) exists but has none of the usual Minecraft folders (mods/, plugins/, world/, config/) or files (server.properties, eula.txt). You can still save — Moor will pin the path and Quick Access will fill in as folders appear.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.caption)
        case .saved:
            Label("Saved — Moor will use this path going forward.", systemImage: "checkmark.circle.fill")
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
