import Foundation
import Combine

/// Cross-cutting safety advisory shown before any mutation that changes
/// what a running server sees (mod add/remove/update, modpack install,
/// future config save, future plugin add/remove). Moor is SFTP-only —
/// we can't actually stop the server, so the advisory is informational:
/// it tells the user what we're about to change and suggests they stop
/// the server first. It never blocks.
///
/// The advisory is session-scoped: the user can opt out of future
/// reminders per `(connectionID, OperationKind)` pair for the current
/// app session. Restart clears the opt-outs — new users still see the
/// advisory, power users aren't pestered.
public enum RestartAdvisory {
    /// Kind of operation the advisory precedes. Used as a dimension of
    /// the suppression key so opting out of "mod updates" doesn't also
    /// suppress "config save".
    public enum OperationKind: String, Hashable, Sendable, CaseIterable {
        case modRemoval
        case modUpdate
        case modAdd
        case modpackInstall
        /// Reserved for M8's Config Explorer save flow.
        case configSave
        /// Reserved for M7's plugin jar add/remove parity.
        case pluginAddOrRemove
    }

    /// Everything a caller needs to present the sheet. Identifiable so
    /// SwiftUI's `.sheet(item:)` keys off it cleanly.
    public struct Request: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let connectionID: UUID
        public let operation: OperationKind
        /// Sheet title. Example: "Stop the server before continuing".
        public let title: String
        /// One bullet line per change. Keep concise — "Remove 3 jars",
        /// "Update 2 jars to newer versions". Rendered as a list.
        public let changeSummary: [String]
        /// Body prose rendered between the summary + the opt-out
        /// checkbox. Explains *why* restarting matters for this op.
        public let bodyText: String

        public init(
            id: UUID = UUID(),
            connectionID: UUID,
            operation: OperationKind,
            title: String,
            changeSummary: [String],
            bodyText: String
        ) {
            self.id = id
            self.connectionID = connectionID
            self.operation = operation
            self.title = title
            self.changeSummary = changeSummary
            self.bodyText = bodyText
        }
    }
}

/// Tracks which `(connectionID, OperationKind)` pairs the user opted out
/// of during this app session. In-memory only — no persistence, no
/// cross-process sync. The `@MainActor` constraint matches the single
/// consumer (UI layer); the store is injected into the environment so
/// view models can check/record without plumbing a shared reference.
@MainActor
public final class RestartAdvisoryStore: ObservableObject {
    private struct Key: Hashable {
        let connectionID: UUID
        let operation: RestartAdvisory.OperationKind
    }

    private var suppressed: Set<Key> = []

    public init() {}

    public func shouldSuppress(
        connectionID: UUID,
        operation: RestartAdvisory.OperationKind
    ) -> Bool {
        suppressed.contains(Key(connectionID: connectionID, operation: operation))
    }

    public func markSuppressed(
        connectionID: UUID,
        operation: RestartAdvisory.OperationKind
    ) {
        suppressed.insert(Key(connectionID: connectionID, operation: operation))
    }

    /// Test-only hook. Production code never clears session state.
    public func reset() {
        suppressed.removeAll()
    }
}
