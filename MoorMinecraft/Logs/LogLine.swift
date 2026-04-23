import Foundation

/// One line of a Minecraft server log. Paper/Spigot/vanilla all use the
/// same `[HH:MM:SS] [Thread/LEVEL]: message` shape, though sub-loader
/// lines sometimes insert a second bracketed tag (`[FabricLoader]`).
///
/// When a line doesn't match the expected prefix — e.g. stack-trace
/// continuation lines like `\tat java.base/...` — we surface it with
/// `level == nil` so the UI can render it as a continuation of the
/// previous entry.
public struct LogLine: Sendable, Equatable, Hashable, Identifiable {
    public enum Level: String, Sendable, Hashable, Codable, CaseIterable {
        case trace
        case debug
        case info
        case warn
        case error
        case fatal

        /// Numeric severity for threshold filtering ("show WARN+").
        public var severity: Int {
            switch self {
            case .trace: return 0
            case .debug: return 1
            case .info:  return 2
            case .warn:  return 3
            case .error: return 4
            case .fatal: return 5
            }
        }

        public var displayName: String {
            switch self {
            case .trace: return "TRACE"
            case .debug: return "DEBUG"
            case .info:  return "INFO"
            case .warn:  return "WARN"
            case .error: return "ERROR"
            case .fatal: return "FATAL"
            }
        }
    }

    public let id: UUID
    /// `HH:MM:SS` string as written in the log. Preserved verbatim —
    /// the UI renders exactly what was on disk so there's no confusion
    /// about timezones.
    public let timestamp: String?
    /// Thread name (e.g. `"Server thread"`, `"DedicatedServer"`).
    public let thread: String?
    /// Parsed level. `nil` for continuation / stack-trace lines that
    /// don't carry their own level.
    public let level: Level?
    /// Body of the line — everything after the prefix `: `. For
    /// continuation lines this is the whole raw line.
    public let message: String
    /// The original source line, uninterpreted. Powers copy-to-clipboard
    /// of the exact bytes the server wrote.
    public let rawLine: String

    public init(
        id: UUID = UUID(),
        timestamp: String?,
        thread: String?,
        level: Level?,
        message: String,
        rawLine: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.thread = thread
        self.level = level
        self.message = message
        self.rawLine = rawLine
    }

    /// Continuation lines carry stack-trace context for the *previous*
    /// entry. Surfacing this lets the UI group them visually or hide
    /// them under an expander when the user is only looking at ERRORs.
    public var isContinuation: Bool { level == nil }
}
