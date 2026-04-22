import SwiftUI
import MoorCore

/// Small colored circle that reflects a connection's live status.
/// Connecting state gently pulses; other states are static.
struct ConnectionStatusDot: View {
    let status: ConnectionStatus

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .overlay(
                Circle()
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .opacity(status.isConnecting ? pulseOpacity : 1.0)
            .animation(
                status.isConnecting
                    ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true)
                    : .default,
                value: status.isConnecting
            )
            .help(tooltip)
            .accessibilityLabel(tooltip)
    }

    @State private var pulseOpacity: Double = 0.4

    private var color: Color {
        switch status {
        case .disconnected: return .secondary
        case .connecting: return .yellow
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var tooltip: String {
        switch status {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed(let message): return "Failed: \(message)"
        }
    }
}

private extension ConnectionStatus {
    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }
}
