import SwiftUI
import MoorMinecraft

/// One row in the latest-log list. Monospaced body, color-coded level
/// badge, dim-gray timestamp. Continuation lines (stack traces, banner
/// art) render with subdued styling + a left indent so they visually
/// group under the previous entry.
struct LogLineRowView: View {
    let line: LogLine

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            timestampColumn
            if let level = line.level {
                levelBadge(level)
            } else {
                // Reserve the level column's width for continuations so
                // the message text stays vertically aligned under its
                // parent line's message.
                Text("").frame(width: 48, height: 12)
            }
            messageColumn
        }
        .padding(.vertical, 1)
        .padding(.horizontal, 12)
        .background(rowBackground)
    }

    private var timestampColumn: some View {
        Text(line.timestamp ?? "")
            .font(.caption.monospaced())
            .foregroundStyle(.tertiary)
            .frame(width: 64, alignment: .leading)
    }

    private func levelBadge(_ level: LogLine.Level) -> some View {
        Text(level.displayName)
            .font(.caption2.weight(.semibold).monospaced())
            .foregroundStyle(badgeForeground(level))
            .frame(width: 48, alignment: .leading)
    }

    private var messageColumn: some View {
        Text(messageText)
            .font(.callout.monospaced())
            .foregroundStyle(messageForeground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var messageText: String {
        if line.isContinuation {
            // Preserve the leading tab that marks `\tat …` stack frames —
            // that's a meaningful visual signal.
            return line.message
        }
        return line.message
    }

    @ViewBuilder
    private var rowBackground: some View {
        switch line.level {
        case .error, .fatal:
            Color.red.opacity(0.08)
        case .warn:
            Color.orange.opacity(0.08)
        default:
            Color.clear
        }
    }

    private var messageForeground: Color {
        if line.isContinuation { return .secondary }
        switch line.level {
        case .error, .fatal: return .primary
        case .warn: return .primary
        default: return .primary
        }
    }

    private func badgeForeground(_ level: LogLine.Level) -> Color {
        switch level {
        case .trace, .debug: return .secondary
        case .info: return .blue
        case .warn: return .orange
        case .error, .fatal: return .red
        }
    }
}
