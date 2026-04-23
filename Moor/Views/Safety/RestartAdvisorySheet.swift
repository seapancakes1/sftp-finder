import SwiftUI
import MoorCore

/// Advisory sheet shown before any server-mutating operation. Lists the
/// specific changes, explains the restart rationale, and lets the user
/// continue or cancel. "Don't remind me this session" opts the caller
/// out of future advisories for the same `(connectionID, operation)` pair
/// until the app is relaunched.
struct RestartAdvisorySheet: View {
    let request: RestartAdvisory.Request
    let onContinue: (_ suppressFuture: Bool) -> Void
    let onCancel: () -> Void

    @State private var suppressFuture: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.title)
                    .font(.title3.weight(.semibold))
                Text("Moor is about to change files the server reads at runtime.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !request.changeSummary.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Changes about to apply:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(request.changeSummary, id: \.self) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("•").foregroundStyle(.secondary)
                                Text(line).font(.callout)
                            }
                        }
                    }
                }
            }

            Text(request.bodyText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $suppressFuture) {
                Text("Don't remind me again for this server this session")
                    .font(.caption)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Continue anyway") { onContinue(suppressFuture) }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
        }
        .padding(16)
    }
}
