import Foundation

/// Parses raw log text (lines separated by `\n`) into structured
/// `LogLine` records. Handles Paper / Spigot / vanilla / Forge / Fabric
/// / NeoForge — all of which share the same Log4j prefix shape:
/// `[HH:MM:SS] [Thread/LEVEL]: message`. Continuation lines (stack
/// traces, banner art, `Preparing start region…` multi-line output)
/// are surfaced as level-less entries so the UI can group them with
/// the preceding line.
public enum LogParser {
    /// Strict-enough regex to avoid matching bracketed content in the
    /// message body (e.g. `[INFO]: Unknown mod [test]`). Only the
    /// leading `[timestamp] [thread/level]: ` prefix counts as a new
    /// entry.
    private static let prefixRegex: NSRegularExpression = {
        let pattern = #"^\[(\d{2}:\d{2}:\d{2})\]\s*\[([^\]]+)\]:\s*(.*)$"#
        // swiftlint:disable:next force_try — static pattern, compile-time valid
        return try! NSRegularExpression(pattern: pattern)
    }()

    public static func parse(_ text: String) -> [LogLine] {
        var results: [LogLine] = []
        for rawLine in text.components(separatedBy: "\n") {
            // Drop trailing CR (Windows-hosted servers).
            let clean = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            results.append(parseLine(clean))
        }
        // Trim a trailing empty line from text that ended in `\n`.
        if let last = results.last, last.rawLine.isEmpty {
            results.removeLast()
        }
        return results
    }

    /// Parse a single line. Public so tests + the streaming fetcher
    /// can both call it.
    public static func parseLine(_ raw: String) -> LogLine {
        let range = NSRange(raw.startIndex..., in: raw)
        if let match = prefixRegex.firstMatch(in: raw, range: range),
           match.numberOfRanges >= 4,
           let tsRange = Range(match.range(at: 1), in: raw),
           let threadLevelRange = Range(match.range(at: 2), in: raw),
           let bodyRange = Range(match.range(at: 3), in: raw) {
            let timestamp = String(raw[tsRange])
            let threadLevel = String(raw[threadLevelRange])
            let body = String(raw[bodyRange])
            let (thread, level) = splitThreadLevel(threadLevel)
            return LogLine(
                timestamp: timestamp,
                thread: thread,
                level: level,
                message: body,
                rawLine: raw
            )
        }
        // Continuation: stack traces (`\tat …`), banner rows, plain
        // text printed outside Log4j. Preserve the raw bytes.
        return LogLine(
            timestamp: nil,
            thread: nil,
            level: nil,
            message: raw,
            rawLine: raw
        )
    }

    /// Splits `"Server thread/INFO"` → (`"Server thread"`, `.info`).
    /// The last `/` is the level separator; anything before is the
    /// thread name (which itself can contain `/` for nested loaders).
    private static func splitThreadLevel(_ s: String) -> (thread: String?, level: LogLine.Level?) {
        guard let lastSlash = s.lastIndex(of: "/") else {
            return (s, nil)
        }
        let levelPart = String(s[s.index(after: lastSlash)...]).uppercased()
        let threadPart = String(s[..<lastSlash])
        let level = LogLine.Level.allCases.first { $0.displayName == levelPart }
        return (threadPart, level)
    }
}
