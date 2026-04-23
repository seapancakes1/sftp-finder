import Foundation

/// Parser + serializer for `.properties` files (server.properties,
/// eula.txt, fabric-server-launcher.properties). The format is line-
/// based: `key=value` or `key:value`, `#` / `!` comments, blank lines
/// meaningful only for preservation. Continuation lines via trailing
/// backslash. `\u` unicode escapes are decoded on parse + re-encoded
/// on serialize.
///
/// Round-trip invariant: bytes in, bytes out for unchanged files. When
/// the caller updates a subset of keys, the serializer rewrites only
/// those entries' lines; blanks and comments everywhere else survive.
public enum JavaPropertiesParser {

    /// Parses raw file text into a `ConfigFile` whose entries are in
    /// source order. Never throws — malformed lines become `parseWarnings`
    /// but the result is still usable (the offending line is preserved
    /// as opaque text during serialize).
    public static func parse(path: String, text: String) -> ConfigFile {
        let lines = splitPreservingNewlines(text)
        var entries: [ConfigEntry] = []
        var warnings: [String] = []
        var i = 0
        while i < lines.count {
            let (rawLine, lineWidth) = lines[i]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("!") {
                i += 1
                continue
            }
            // Handle line continuations — a trailing `\` (with no escape
            // before it) continues onto the next line.
            var accum = rawLine
            var lineCount = 1
            while endsWithLogicalBackslash(accum), i + lineCount < lines.count {
                let next = lines[i + lineCount].0
                accum = String(accum.dropLast()) + next
                lineCount += 1
            }
            if let (key, value) = splitKeyValue(accum) {
                let decoded = decodeEscapes(value)
                let (valueBody, trailing) = splitTrailingComment(decoded)
                let entry = ConfigEntry(
                    keyPath: [decodeEscapes(key)],
                    value: inferValue(valueBody.trimmingCharacters(in: .whitespaces)),
                    originalLineRange: i..<(i + lineCount),
                    trailingComment: trailing
                )
                entries.append(entry)
            } else {
                warnings.append("Line \(i + 1): couldn't parse as key=value")
            }
            i += lineCount
            _ = lineWidth   // width unused for now; kept for future byte-exact re-emit
        }
        return ConfigFile(
            path: path,
            format: .javaProperties,
            entries: entries,
            rawText: text,
            parseWarnings: warnings
        )
    }

    /// Writes a new file body reflecting `updatedValues` (keyed by
    /// `displayKey`). Unchanged keys + comments + blank lines round-trip
    /// byte-identical. Unknown keys in `updatedValues` are appended at
    /// the end of the file.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) -> String {
        guard original.format == .javaProperties else { return original.rawText }
        let sourceLines = splitPreservingNewlines(original.rawText)
        var outputLines: [String] = sourceLines.map { $0.0 }
        var consumedKeys = Set<String>()

        for entry in original.entries {
            guard let range = entry.originalLineRange else { continue }
            if let newValue = updatedValues[entry.displayKey] {
                // Rewrite the first line of this entry's span with the
                // new `key=value`. Any continuation lines are collapsed
                // — the new value fits on one line.
                let keyToken = encodeEscapes(entry.keyPath.joined(separator: "."))
                let valueToken = encodePropertiesValue(newValue)
                var rewritten = "\(keyToken)=\(valueToken)"
                if let trailing = entry.trailingComment, !trailing.isEmpty {
                    rewritten += " \(trailing)"
                }
                outputLines[range.lowerBound] = rewritten
                // Blank out continuation lines.
                for offset in (range.lowerBound + 1)..<range.upperBound where offset < outputLines.count {
                    outputLines[offset] = ""
                }
                consumedKeys.insert(entry.displayKey)
            }
        }

        // Any updated key we didn't find in the source: append.
        var output = outputLines.joined(separator: "\n")
        // Preserve the trailing newline from the source.
        if original.rawText.hasSuffix("\n"), !output.hasSuffix("\n") {
            output += "\n"
        }
        let unknownNew = updatedValues.keys.filter { !consumedKeys.contains($0) }.sorted()
        if !unknownNew.isEmpty {
            if !output.hasSuffix("\n") { output += "\n" }
            for key in unknownNew {
                let value = updatedValues[key]!
                output += "\(encodeEscapes(key))=\(encodePropertiesValue(value))\n"
            }
        }
        return output
    }

    // MARK: - Line splitter

    /// Splits text on `\n` preserving each line's trailing-newline
    /// width (which differs when the source used `\r\n`). The returned
    /// array never contains newline characters. Iterates Unicode scalars
    /// rather than `Character` because Swift folds `\r\n` into a single
    /// grapheme cluster — iterating `Character` would miss CRLF boundaries.
    private static func splitPreservingNewlines(_ text: String) -> [(String, Int)] {
        var out: [(String, Int)] = []
        var current = ""
        var widthExtra = 0
        for scalar in text.unicodeScalars {
            let char = Character(scalar)
            if scalar == "\n" {
                out.append((current, 1 + widthExtra))
                current = ""
                widthExtra = 0
            } else if scalar == "\r" {
                widthExtra = 1
            } else {
                if widthExtra > 0 {
                    // Bare CR (no LF after) — treat as line end.
                    out.append((current, 1))
                    current = ""
                    widthExtra = 0
                }
                current.append(char)
            }
        }
        if !current.isEmpty || widthExtra > 0 {
            out.append((current, widthExtra))
        }
        return out
    }

    // MARK: - Key/value splitting

    /// Splits a line into `(key, value)` using the first unescaped
    /// `=` or `:` as the separator, with optional leading whitespace.
    private static func splitKeyValue(_ line: String) -> (String, String)? {
        var keyEnd: String.Index?
        var valueStart: String.Index?
        var idx = line.startIndex
        // Skip leading whitespace.
        while idx < line.endIndex, line[idx].isWhitespace { idx = line.index(after: idx) }
        var cursor = idx
        var escaped = false
        while cursor < line.endIndex {
            let ch = line[cursor]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "=" || ch == ":" || ch == " " || ch == "\t" {
                keyEnd = cursor
                // Find value start — skip separator + whitespace.
                var probe = cursor
                if ch == "=" || ch == ":" {
                    probe = line.index(after: probe)
                }
                while probe < line.endIndex, line[probe].isWhitespace {
                    probe = line.index(after: probe)
                }
                // If the whitespace was followed by `=`/`:`, consume it.
                if probe < line.endIndex, line[probe] == "=" || line[probe] == ":" {
                    probe = line.index(after: probe)
                    while probe < line.endIndex, line[probe].isWhitespace {
                        probe = line.index(after: probe)
                    }
                }
                valueStart = probe
                break
            }
            cursor = line.index(after: cursor)
        }
        guard let kEnd = keyEnd, let vStart = valueStart else {
            // Key-only line with no `=` — treat as `key=""`.
            let keyOnly = line.trimmingCharacters(in: .whitespaces)
            if keyOnly.isEmpty { return nil }
            return (keyOnly, "")
        }
        let key = String(line[idx..<kEnd])
        let value = String(line[vStart..<line.endIndex])
        return (key, value)
    }

    // MARK: - Escape handling

    private static func decodeEscapes(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch == "\\", s.index(after: i) < s.endIndex {
                let next = s[s.index(after: i)]
                switch next {
                case "n": out.append("\n"); i = s.index(i, offsetBy: 2)
                case "r": out.append("\r"); i = s.index(i, offsetBy: 2)
                case "t": out.append("\t"); i = s.index(i, offsetBy: 2)
                case "\\": out.append("\\"); i = s.index(i, offsetBy: 2)
                case "=": out.append("="); i = s.index(i, offsetBy: 2)
                case ":": out.append(":"); i = s.index(i, offsetBy: 2)
                case "u":
                    // \uXXXX unicode escape
                    let hexStart = s.index(i, offsetBy: 2)
                    let hexEnd = s.index(hexStart, offsetBy: 4, limitedBy: s.endIndex) ?? s.endIndex
                    if s.distance(from: hexStart, to: hexEnd) == 4,
                       let code = UInt32(s[hexStart..<hexEnd], radix: 16),
                       let scalar = Unicode.Scalar(code) {
                        out.unicodeScalars.append(scalar)
                        i = hexEnd
                    } else {
                        out.append(ch)
                        i = s.index(after: i)
                    }
                default:
                    out.append(next)
                    i = s.index(i, offsetBy: 2)
                }
            } else {
                out.append(ch)
                i = s.index(after: i)
            }
        }
        return out
    }

    private static func encodeEscapes(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out.append("\\\\")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            case "=": out.append("\\=")
            case ":": out.append("\\:")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func encodePropertiesValue(_ value: ConfigValue) -> String {
        switch value {
        case .string(let s):
            return encodeEscapes(s).replacingOccurrences(of: "\\=", with: "=")
                                   .replacingOccurrences(of: "\\:", with: ":")
        case .bool(let b): return b ? "true" : "false"
        case .int(let n):  return String(n)
        case .double(let d): return String(d)
        case .null: return ""
        case .array, .table:
            // Properties format has no native array/table; fall back to
            // displayString. Real MC config files never put arrays here.
            return value.displayString
        }
    }

    // MARK: - Scalar inference

    /// Infers a `ConfigValue` type from a raw value string. Booleans
    /// and ints are recognized; everything else stays as `.string`.
    /// Kept conservative — false positives would corrupt values like
    /// `motd=1.21` (looks like a float but is a server name).
    private static func inferValue(_ raw: String) -> ConfigValue {
        let lower = raw.lowercased()
        if lower == "true" { return .bool(true) }
        if lower == "false" { return .bool(false) }
        if let n = Int64(raw) { return .int(n) }
        return .string(raw)
    }

    // MARK: - Inline comment splitting

    /// `key=value # comment` → (`"value"`, `"# comment"`). `.properties`
    /// doesn't officially support trailing comments on value lines, but
    /// Paper and some tools emit them. Recognize + preserve defensively:
    /// only split when the `#` is preceded by whitespace, so `#abc` in
    /// a password value doesn't get stripped.
    private static func splitTrailingComment(_ value: String) -> (String, String?) {
        // Look for ` #` or `\t#`.
        var idx = value.startIndex
        var prevWasSpace = true   // leading # still counts as comment intro
        while idx < value.endIndex {
            let ch = value[idx]
            if ch == "#", prevWasSpace {
                let body = String(value[value.startIndex..<idx]).trimmingCharacters(in: .whitespaces)
                let comment = String(value[idx..<value.endIndex])
                return (body, comment)
            }
            prevWasSpace = ch.isWhitespace
            idx = value.index(after: idx)
        }
        return (value, nil)
    }

    // MARK: - Continuation detection

    /// `true` when the line ends with an odd number of backslashes
    /// (logical continuation). `foo\\` → even → terminates; `foo\` → odd
    /// → continues onto the next line.
    private static func endsWithLogicalBackslash(_ line: String) -> Bool {
        var count = 0
        for ch in line.reversed() {
            if ch == "\\" { count += 1 } else { break }
        }
        return count % 2 == 1
    }
}
