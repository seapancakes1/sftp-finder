import SwiftUI
import MoorMinecraft

/// Shared row view for both the "Scan Mods" and "Jar Upload" sheets. Shows
/// a filename + size + classification badge + attribution + single toggle.
/// The toggle's meaning is flow-specific (remove vs upload), so the label
/// is passed in.
struct ClientModScanRowView: View {
    let filename: String
    let size: Int64
    let classification: ClientModClassification
    @Binding var isChecked: Bool
    /// Tooltip only — the toggle itself is labelless for visual density.
    /// Example values: "Remove from server", "Upload to server".
    let toggleHelp: String

    var body: some View {
        Button(action: { isChecked.toggle() }) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                    .help(toggleHelp)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(filename)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(sizeString)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        sideBadge
                        Text(classification.attributionString)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Derived

    private var sizeString: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    private var sideBadge: some View {
        let (text, symbol, tint) = badgeDescriptor
        return HStack(spacing: 3) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.caption2)
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(
            Capsule().fill(tint.opacity(0.12))
        )
    }

    private var badgeDescriptor: (String, String, Color) {
        switch classification.side {
        case .clientOnly:
            let confidence = classification.isHighConfidence ? "Client-only" : "Likely client-only"
            return (confidence, "xmark.shield.fill", .red)
        case .serverSafe:
            return ("Server-safe", "checkmark.shield.fill", .green)
        case .unknown:
            return ("Unknown", "questionmark.circle", .secondary)
        }
    }
}
