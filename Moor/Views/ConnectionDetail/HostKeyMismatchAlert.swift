import SwiftUI
import MoorCore

/// Reusable alert content shown when a server presents a different host key
/// than the one we previously trusted. The user must affirmatively accept
/// the change or keep the old trust — we never silently update.
struct HostKeyMismatchAlert: ViewModifier {
    @Binding var mismatch: MismatchInfo?
    let onAccept: () async -> Void

    struct MismatchInfo: Identifiable {
        let id = UUID()
        let expected: KnownHost
        let actualDisplay: String
    }

    func body(content: Content) -> some View {
        content.alert(
            "The server's identity has changed",
            isPresented: Binding(
                get: { mismatch != nil },
                set: { if !$0 { mismatch = nil } }
            ),
            presenting: mismatch
        ) { info in
            Button("Keep Old Trust", role: .cancel) { mismatch = nil }
            Button("Accept New Key", role: .destructive) {
                Task { await onAccept() }
            }
        } message: { info in
            Text("""
            \(info.expected.host):\(String(info.expected.port)) first trusted on \(info.expected.firstSeen.formatted(date: .abbreviated, time: .shortened)).

            Previously: \(info.expected.display)
            Now presenting: \(info.actualDisplay)

            Accept only if you're sure the server was legitimately reinstalled or \
            reprovisioned. If you're unsure, keep the old trust and investigate.
            """)
        }
    }
}

extension View {
    func hostKeyMismatchAlert(
        _ mismatch: Binding<HostKeyMismatchAlert.MismatchInfo?>,
        onAccept: @escaping () async -> Void
    ) -> some View {
        modifier(HostKeyMismatchAlert(mismatch: mismatch, onAccept: onAccept))
    }
}
