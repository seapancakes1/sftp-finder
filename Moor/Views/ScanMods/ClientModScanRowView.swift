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
    /// Optional — when provided and `hasMismatch`, surfaces an orange
    /// version/loader pill next to the classification badge. ScanMods
    /// (filename-only) passes nil; JarUpload passes the result of a Modrinth
    /// API lookup.
    let versionConflict: VersionConflict?
    /// Optional display string for an available update (e.g. `"0.5.9"`).
    /// ScanMods populates this when Modrinth has a newer compatible
    /// version of the mod than what's installed. `nil` everywhere else.
    let availableUpdateVersion: String?
    @Binding var isChecked: Bool
    /// Tooltip only — the toggle itself is labelless for visual density.
    /// Example values: "Remove from server", "Upload to server".
    let toggleHelp: String
    /// Secondary "Update" action binding, rendered as a second checkbox
    /// to the right of `isChecked`. When non-nil AND
    /// `availableUpdateVersion != nil`, the row shows two mutually
    /// exclusive checkboxes; ScanMods drives both, JarUpload leaves this
    /// nil (it has no concept of updates).
    @Binding var isUpdateChecked: Bool
    /// Whether to render the Update checkbox at all. Decoupled from the
    /// binding so the default binding (`.constant(false)`) works.
    let supportsUpdate: Bool
    /// True when the user marked this jar as server-safe despite the
    /// classifier flagging it client-only. Renders the badge green
    /// with "(override)" suffix; tapping still opens the override
    /// popover so the user can revert.
    let isClientOnlyOverridden: Bool
    /// Called when the user picks "Mark as server-safe" / "Revert to
    /// client-only" from the badge's popover. `nil` disables the
    /// tappable-badge behavior for surfaces that don't support
    /// overrides (JarUpload).
    let onToggleClientOnlyOverride: (() -> Void)?

    @State private var showOverridePopover: Bool = false

    init(
        filename: String,
        size: Int64,
        classification: ClientModClassification,
        versionConflict: VersionConflict? = nil,
        availableUpdateVersion: String? = nil,
        isChecked: Binding<Bool>,
        toggleHelp: String,
        isUpdateChecked: Binding<Bool> = .constant(false),
        supportsUpdate: Bool = false,
        isClientOnlyOverridden: Bool = false,
        onToggleClientOnlyOverride: (() -> Void)? = nil
    ) {
        self.filename = filename
        self.size = size
        self.classification = classification
        self.versionConflict = versionConflict
        self.availableUpdateVersion = availableUpdateVersion
        self._isChecked = isChecked
        self.toggleHelp = toggleHelp
        self._isUpdateChecked = isUpdateChecked
        self.supportsUpdate = supportsUpdate
        self.isClientOnlyOverridden = isClientOnlyOverridden
        self.onToggleClientOnlyOverride = onToggleClientOnlyOverride
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: {
                if isChecked {
                    isChecked = false
                } else {
                    isChecked = true
                    if supportsUpdate { isUpdateChecked = false }
                }
            }) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.body)
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                    .help(toggleHelp)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isChecked ? "Uncheck \(filename)" : "Remove \(filename)")
            if supportsUpdate {
                if availableUpdateVersion != nil {
                    Button(action: {
                        if isUpdateChecked {
                            isUpdateChecked = false
                        } else {
                            isUpdateChecked = true
                            isChecked = false
                        }
                    }) {
                        // Unchecked Update uses an up-arrow outline so
                        // it's visually distinct from the plain
                        // `square` used by Remove. When they both sit
                        // side-by-side on an updatable-and-flagged row,
                        // the user can tell them apart at a glance.
                        Image(systemName: isUpdateChecked ? "arrow.up.square.fill" : "arrow.up.square")
                            .font(.body)
                            .foregroundStyle(isUpdateChecked ? Color.blue : Color.blue.opacity(0.6))
                            .frame(width: 18)
                            .help("Download the newest compatible version from Modrinth and replace this jar")
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isUpdateChecked ? "Cancel update for \(filename)" : "Update \(filename)")
                } else {
                    Color.clear.frame(width: 18, height: 18)
                }
            }
            Button(action: {
                if isChecked {
                    isChecked = false
                } else {
                    isChecked = true
                    if supportsUpdate { isUpdateChecked = false }
                }
            }) {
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
                        if let versionConflict, versionConflict.hasMismatch {
                            versionBadge(versionConflict)
                        }
                        if let availableUpdateVersion {
                            updateBadge(version: availableUpdateVersion)
                        }
                        Text(classification.attributionString)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    // MARK: - Derived

    private var sizeString: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    @ViewBuilder
    private var sideBadge: some View {
        let (text, symbol, tint) = badgeDescriptor
        let canOverride = onToggleClientOnlyOverride != nil
            && (classification.side == .clientOnly || isClientOnlyOverridden)
        let badge = HStack(spacing: 3) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.caption2)
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(tint.opacity(0.12)))
        if canOverride {
            Button(action: { showOverridePopover = true }) {
                badge
                    .overlay(alignment: .trailing) {
                        // Small caret hints the badge is tappable.
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7, weight: .semibold))
                            .foregroundStyle(tint.opacity(0.7))
                            .padding(.trailing, -2)
                    }
                    .padding(.trailing, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isClientOnlyOverridden
                  ? "You marked this jar as server-safe. Click to revert."
                  : "Click to mark this jar as acceptable on this server.")
            .accessibilityLabel(isClientOnlyOverridden
                                ? "Revert server-safe override for \(filename)"
                                : "Override client-only flag for \(filename)")
            .popover(isPresented: $showOverridePopover, arrowEdge: .bottom) {
                overridePopoverContent
            }
        } else {
            badge
        }
    }

    private var overridePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isClientOnlyOverridden ? "checkmark.shield.fill" : "xmark.shield.fill")
                    .foregroundStyle(isClientOnlyOverridden ? .green : .red)
                Text(isClientOnlyOverridden ? "Marked as server-safe" : "Flagged as client-only")
                    .font(.subheadline.weight(.semibold))
            }
            Text(isClientOnlyOverridden
                 ? "Moor still considers this jar client-only, but you've told it to treat the jar as acceptable on this server. Revert to restore the original flag."
                 : "Moor's client-only database flagged this jar, based on matching its bytes. If you know this mod works on your specific server, mark it acceptable and Moor will stop flagging it for this connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                onToggleClientOnlyOverride?()
                showOverridePopover = false
            } label: {
                Text(isClientOnlyOverridden ? "Revert to client-only" : "Mark as server-safe")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 280)
    }

    private var badgeDescriptor: (String, String, Color) {
        if isClientOnlyOverridden {
            return ("Server-safe (override)", "checkmark.shield.fill", .green)
        }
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

    @ViewBuilder
    private func versionBadge(_ conflict: VersionConflict) -> some View {
        let text = Self.versionBadgeText(for: conflict)
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text)
        }
        .font(.caption2)
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.orange.opacity(0.12)))
    }

    private static func versionBadgeText(for conflict: VersionConflict) -> String {
        var parts: [String] = []
        if case .mismatch(let serverVer, _) = conflict.mc {
            parts.append("MC \u{2260} \(serverVer)")
        }
        if case .mismatch(let serverLoader, _) = conflict.loader {
            parts.append("Loader \u{2260} \(serverLoader.capitalized)")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func updateBadge(version: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.up.circle.fill")
            Text("Update: \(version)")
        }
        .font(.caption2)
        .foregroundStyle(Color.blue)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.blue.opacity(0.12)))
    }
}
