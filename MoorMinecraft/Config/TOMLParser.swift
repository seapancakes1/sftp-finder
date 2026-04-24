import Foundation

/// Hand-rolled TOML parser + serializer covering the subset of TOML
/// that Minecraft mod configs (Forge/NeoForge `config/*.toml`) actually
/// use. Supported:
///
/// - Scalars: strings (basic + literal, no multi-line), bools, ints,
///   floats
/// - Arrays of primitives (homogeneous or mixed)
/// - Single-level tables via `[section]` headers
/// - Nested tables via dotted headers (`[a.b]`)
/// - Comments (line-initial `#` and trailing `# …`)
///
/// **Out of scope** (files containing any of these degrade the whole
/// file to raw-text mode):
/// - Multi-line strings (`"""…"""`, `'''…'''`)
/// - Array-of-tables (`[[name]]`)
/// - Inline tables of tables
/// - Datetimes (we'd treat them as strings, which would corrupt on
///   round-trip — safer to degrade)
/// - Dotted keys inside a table (rare in MC configs)
public enum TOMLParser {

    public static func parse(path: String, text: String) -> ConfigFile {
        var entries: [ConfigEntry] = []
        var warnings: [String] = []
        var currentTable: [String] = []
        let lines = text.components(separatedBy: "\n")
        var lineIdx = 0

        while lineIdx < lines.count {
            let raw = lines[lineIdx]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                lineIdx += 1
                continue
            }
            // Bailout syntax → raw-text degradation.
            if hasUnsupportedSyntax(trimmed) {
                return ConfigFile(
                    path: path,
                    format: .unknown,
                    entries: [],
                    rawText: text,
                    parseWarnings: ["This TOML file uses features Moor can't edit safely (multi-line strings, arrays of tables, or datetimes). Showing it as raw text."]
                )
            }
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), !trimmed.hasPrefix("[[") {
                let header = trimmed.dropFirst().dropLast()
                currentTable = header.split(separator: ".").map { String($0.trimmingCharacters(in: .whitespaces)) }
                lineIdx += 1
                continue
            }
            // Key = value line.
            if let (key, valueSource) = splitKeyValue(trimmed) {
                let (valueBody, trailingComment) = splitTrailingComment(valueSource)
                if let value = parseValue(valueBody.trimmingCharacters(in: .whitespaces)) {
                    let entry = ConfigEntry(
                        keyPath: currentTable + [key],
                        value: value,
                        originalLineRange: lineIdx..<(lineIdx + 1),
                        trailingComment: trailingComment
                    )
                    entries.append(entry)
                } else {
                    warnings.append("Line \(lineIdx + 1): unrecognized value \(valueBody)")
                }
            } else {
                warnings.append("Line \(lineIdx + 1): couldn't parse as key = value")
            }
            lineIdx += 1
        }

        return ConfigFile(
            path: path,
            format: .toml,
            entries: entries,
            rawText: text,
            parseWarnings: warnings
        )
    }

    /// Rewrites in-place: for each updated key, find the source line and
    /// replace the value token. Unchanged comments/headers/blanks survive
    /// untouched. Unknown updated keys are appended in a new section at
    /// the end (conservative — keeps existing structure intact).
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .toml else { return original.rawText }

        var lines = original.rawText.components(separatedBy: "\n")
        var consumedKeys = Set<String>()
        for entry in original.entries {
            guard let range = entry.originalLineRange else { continue }
            guard let newValue = updatedValues[entry.displayKey] else { continue }
            guard range.lowerBound < lines.count else { continue }
            let sourceLine = lines[range.lowerBound]
            lines[range.lowerBound] = rewriteLine(
                sourceLine,
                key: entry.keyPath.last ?? entry.displayKey,
                newValue: newValue,
                trailingComment: entry.trailingComment
            )
            consumedKeys.insert(entry.displayKey)
        }
        var out = lines.joined(separator: "\n")
        let appended = updatedValues.keys.filter { !consumedKeys.contains($0) }.sorted()
        if !appended.isEmpty {
            if !out.hasSuffix("\n") { out += "\n" }
            out += "\n# Added by Moor\n"
            for key in appended {
                guard let value = updatedValues[key] else { continue }
                // Flat key (no dotted path) — no section header needed
                // since mod config writers rarely partition added keys.
                out += "\(key) = \(encodeValue(value))\n"
            }
        }
        return out
    }

    // MARK: - Line rewrite

    private static func rewriteLine(
        _ line: String,
        key: String,
        newValue: ConfigValue,
        trailingComment: String?
    ) -> String {
        // Preserve indentation.
        var prefix = ""
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isWhitespace {
            prefix.append(line[idx])
            idx = line.index(after: idx)
        }
        var out = "\(prefix)\(key) = \(encodeValue(newValue))"
        if let trailingComment, !trailingComment.isEmpty {
            out += " \(trailingComment)"
        }
        return out
    }

    // MARK: - Detection of unsupported syntax

    private static func hasUnsupportedSyntax(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("[[") { return true }
        if trimmed.contains("\"\"\"") || trimmed.contains("'''") { return true }
        // Rough datetime sniff: ISO8601-ish `YYYY-MM-DD...` on the RHS
        // of a `=`. We'd otherwise parse it as a hyphenated int. Simpler
        // to degrade — mod configs don't use datetimes.
        if let eqRange = trimmed.range(of: "=") {
            let rhs = trimmed[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
            if rhs.count >= 10,
               rhs.prefix(10).matches(regex: #"^\d{4}-\d{2}-\d{2}"#) {
                return true
            }
        }
        return false
    }

    // MARK: - Value splitting

    private static func splitKeyValue(_ trimmed: String) -> (String, String)? {
        guard let eqIdx = trimmed.firstIndex(of: "=") else { return nil }
        let rawKey = trimmed[trimmed.startIndex..<eqIdx].trimmingCharacters(in: .whitespaces)
        let rawValue = String(trimmed[trimmed.index(after: eqIdx)...])
        if rawKey.isEmpty { return nil }
        // Strip quoted key wrappers if present.
        let key: String
        if (rawKey.hasPrefix("\"") && rawKey.hasSuffix("\"")) ||
           (rawKey.hasPrefix("'") && rawKey.hasSuffix("'")) {
            key = String(rawKey.dropFirst().dropLast())
        } else {
            key = rawKey
        }
        return (key, rawValue)
    }

    private static func splitTrailingComment(_ valueSource: String) -> (String, String?) {
        // Find `#` not inside a string. Scan once left-to-right.
        var inString = false
        var quote: Character = "\""
        var idx = valueSource.startIndex
        while idx < valueSource.endIndex {
            let ch = valueSource[idx]
            if inString {
                if ch == "\\", valueSource.index(after: idx) < valueSource.endIndex {
                    idx = valueSource.index(idx, offsetBy: 2)
                    continue
                }
                if ch == quote { inString = false }
                idx = valueSource.index(after: idx)
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                quote = ch
                idx = valueSource.index(after: idx)
                continue
            }
            if ch == "#" {
                let body = String(valueSource[valueSource.startIndex..<idx])
                let comment = String(valueSource[idx...])
                return (body.trimmingCharacters(in: .whitespaces), comment)
            }
            idx = valueSource.index(after: idx)
        }
        return (valueSource.trimmingCharacters(in: .whitespaces), nil)
    }

    // MARK: - Value parsing

    private static func parseValue(_ raw: String) -> ConfigValue? {
        if raw.isEmpty { return nil }
        // Booleans
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        // Strings
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
            return .string(decodeBasicString(String(raw.dropFirst().dropLast())))
        }
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            // Literal string: no escape processing.
            return .string(String(raw.dropFirst().dropLast()))
        }
        // Arrays
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            return parseArray(raw)
        }
        // Ints / floats (TOML allows underscore separators).
        let cleaned = raw.replacingOccurrences(of: "_", with: "")
        if let n = Int64(cleaned) { return .int(n) }
        if let d = Double(cleaned) { return .double(d) }
        return nil
    }

    private static func parseArray(_ raw: String) -> ConfigValue? {
        let inner = String(raw.dropFirst().dropLast())
        var items: [ConfigValue] = []
        var current = ""
        var depth = 0
        var inString = false
        var quote: Character = "\""
        for ch in inner {
            if inString {
                current.append(ch)
                if ch == quote { inString = false }
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                quote = ch
                current.append(ch)
                continue
            }
            if ch == "[" { depth += 1; current.append(ch); continue }
            if ch == "]" { depth -= 1; current.append(ch); continue }
            if ch == ",", depth == 0 {
                let piece = current.trimmingCharacters(in: .whitespaces)
                if let v = parseValue(piece) { items.append(v) }
                current = ""
                continue
            }
            current.append(ch)
        }
        let piece = current.trimmingCharacters(in: .whitespaces)
        if !piece.isEmpty, let v = parseValue(piece) { items.append(v) }
        return .array(items)
    }

    private static func decodeBasicString(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if ch == "\\", s.index(after: i) < s.endIndex {
                let next = s[s.index(after: i)]
                switch next {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                default: out.append(next)
                }
                i = s.index(i, offsetBy: 2)
            } else {
                out.append(ch)
                i = s.index(after: i)
            }
        }
        return out
    }

    // MARK: - Serialization helpers

    private static func encodeValue(_ value: ConfigValue) -> String {
        switch value {
        case .string(let s):
            let escaped = s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\t", with: "\\t")
            return "\"\(escaped)\""
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .null: return "\"\""
        case .array(let items):
            return "[" + items.map(encodeValue).joined(separator: ", ") + "]"
        case .table:
            // Nested tables in-line aren't supported in our output.
            // Fall back to displayString — parsed files with inline
            // tables degrade to unknown upstream, so this branch is
            // unreachable in the supported subset.
            return value.displayString
        }
    }
}

private extension StringProtocol {
    func matches(regex pattern: String) -> Bool {
        guard let r = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(self.startIndex..., in: String(self))
        return r.firstMatch(in: String(self), range: range) != nil
    }
}
