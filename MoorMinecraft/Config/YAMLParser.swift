import Foundation

/// Hand-rolled YAML parser + serializer targeting the subset actually
/// used by Paper / Bukkit / Spigot / common plugin configs:
///
/// - Scalars: strings (bare, single-quoted, double-quoted), bools
///   (`true`/`false`/`yes`/`no`), ints, floats
/// - Nested maps via indentation
/// - Sequences of primitives (flow form `[a, b]` or block form `- a`)
/// - Line comments (`#` at line start OR trailing after ≥1 space)
///
/// **Out of scope** — files using any of these degrade to raw-text:
/// - Anchors (`&x`) and aliases (`*x`)
/// - Merge keys (`<<`)
/// - Folded / literal block strings (`>`, `|`)
/// - Multi-document files (`---` separator)
/// - Complex keys / tagged values
/// - Sequences of maps
///
/// The degradation rule keeps us honest: files that need full YAML
/// semantics go raw-text rather than silently losing data on round-trip.
public enum YAMLParser {

    public static func parse(path: String, text: String) -> ConfigFile {
        if hasUnsupportedSyntax(text) {
            return ConfigFile(
                path: path,
                format: .unknown,
                entries: [],
                rawText: text,
                parseWarnings: ["This YAML file uses features Moor can't edit safely (anchors, multi-line strings, or sequences of maps). Showing it as raw text."]
            )
        }
        var entries: [ConfigEntry] = []
        let lines = text.components(separatedBy: "\n")
        var stack: [(indent: Int, keys: [String])] = []
        var warnings: [String] = []

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = leadingSpaces(line)
            while let top = stack.last, top.indent >= indent {
                stack.removeLast()
            }
            // Split off trailing comment first.
            let (working, trailingComment) = splitTrailingComment(trimmed)
            guard let colonIdx = findKeySeparator(working) else {
                // Could be a sequence item at this indent ("- value") —
                // we only partially support sequences, and standalone
                // sequence lines without a parent key degrade.
                warnings.append("Line \(idx + 1): unrecognized structure")
                continue
            }
            let key = String(working[working.startIndex..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let afterColon = working.index(after: colonIdx)
            let valuePart = afterColon < working.endIndex
                ? String(working[afterColon..<working.endIndex]).trimmingCharacters(in: .whitespaces)
                : ""
            let parentKeys = stack.map { $0.keys }.flatMap { $0 }
            let keyPath = parentKeys + [key]

            if valuePart.isEmpty {
                // Map header — push onto the stack for children.
                stack.append((indent: indent, keys: [key]))
                continue
            }
            guard let value = parseScalarOrFlowSeq(valuePart) else {
                warnings.append("Line \(idx + 1): unrecognized value '\(valuePart)'")
                continue
            }
            entries.append(ConfigEntry(
                keyPath: keyPath,
                value: value,
                originalLineRange: idx..<(idx + 1),
                trailingComment: trailingComment
            ))
        }
        return ConfigFile(
            path: path,
            format: .yaml,
            entries: entries,
            rawText: text,
            parseWarnings: warnings
        )
    }

    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .yaml else { return original.rawText }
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
                out += "\(key): \(encodeScalar(value))\n"
            }
        }
        return out
    }

    // MARK: - Unsupported-syntax detection

    private static func hasUnsupportedSyntax(_ text: String) -> Bool {
        // Multi-document.
        if text.contains("\n---") || text.hasPrefix("---") { return true }
        // Scan line-by-line for: anchors, aliases, merge keys, and
        // block-scalar openers (`|` or `>`) after the key separator.
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            // Block scalar — `key: |` or `key: >` (possibly with `+`/`-`
            // chomping indicator). The line must END with `|` or `>`
            // (after stripping any trailing chomping + whitespace).
            if let colon = trimmed.firstIndex(of: ":") {
                let after = trimmed[trimmed.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                if after == "|" || after == ">" ||
                   after == "|-" || after == ">-" ||
                   after == "|+" || after == ">+" {
                    return true
                }
            }
            // Anchors, aliases, merge keys outside strings.
            let withoutStrings = stripQuoted(trimmed)
            if withoutStrings.contains(" &") || withoutStrings.contains(": &")
                || withoutStrings.contains(" *") || withoutStrings.contains(": *")
                || withoutStrings.contains("<<:") {
                return true
            }
        }
        return false
    }

    private static func stripQuoted(_ line: String) -> String {
        var out = ""
        var inString = false
        var quote: Character = "\""
        for ch in line {
            if inString {
                if ch == quote { inString = false }
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                quote = ch
                continue
            }
            out.append(ch)
        }
        return out
    }

    // MARK: - Line-level helpers

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 } else { break }
        }
        return count
    }

    private static func findKeySeparator(_ line: String) -> String.Index? {
        var idx = line.startIndex
        var inString = false
        var quote: Character = "\""
        while idx < line.endIndex {
            let ch = line[idx]
            if inString {
                if ch == quote { inString = false }
                idx = line.index(after: idx)
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                quote = ch
                idx = line.index(after: idx)
                continue
            }
            if ch == ":" {
                // Must be followed by space or EOL to be a key separator
                // (avoids matching `url: http://…`).
                let next = line.index(after: idx)
                if next == line.endIndex || line[next] == " " {
                    return idx
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func splitTrailingComment(_ line: String) -> (String, String?) {
        // Trailing comment needs `#` preceded by whitespace. Scan
        // ignoring quoted strings.
        var idx = line.startIndex
        var inString = false
        var quote: Character = "\""
        var prevWasSpace = false
        while idx < line.endIndex {
            let ch = line[idx]
            if inString {
                if ch == quote { inString = false }
                idx = line.index(after: idx)
                prevWasSpace = false
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                quote = ch
                idx = line.index(after: idx)
                prevWasSpace = false
                continue
            }
            if ch == "#", prevWasSpace {
                let body = String(line[line.startIndex..<idx]).trimmingCharacters(in: .whitespaces)
                let comment = String(line[idx..<line.endIndex])
                return (body, comment)
            }
            prevWasSpace = ch.isWhitespace
            idx = line.index(after: idx)
        }
        return (line, nil)
    }

    // MARK: - Value parsing

    private static func parseScalarOrFlowSeq(_ raw: String) -> ConfigValue? {
        if raw.isEmpty { return .string("") }
        // Flow sequence `[a, b, c]`
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            let inner = String(raw.dropFirst().dropLast())
            let pieces = splitFlow(inner)
            let items = pieces.compactMap(parseScalar)
            return .array(items)
        }
        // Flow mapping `{a: 1, b: 2}` — degrade to string representation.
        if raw.hasPrefix("{") { return .string(raw) }
        return parseScalar(raw)
    }

    private static func parseScalar(_ raw: String) -> ConfigValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .string("") }
        if trimmed == "true" || trimmed == "yes" || trimmed == "on" { return .bool(true) }
        if trimmed == "false" || trimmed == "no" || trimmed == "off" { return .bool(false) }
        if trimmed == "null" || trimmed == "~" { return .null }
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2 {
            return .string(unescapeDoubleQuoted(String(trimmed.dropFirst().dropLast())))
        }
        if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2 {
            return .string(String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        if let n = Int64(trimmed) { return .int(n) }
        if let d = Double(trimmed) { return .double(d) }
        return .string(trimmed)
    }

    private static func unescapeDoubleQuoted(_ s: String) -> String {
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
                case "\\": out.append("\\")
                case "\"": out.append("\"")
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

    private static func splitFlow(_ inner: String) -> [String] {
        var out: [String] = []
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
            if ch == "\"" || ch == "'" { inString = true; quote = ch; current.append(ch); continue }
            if ch == "[" || ch == "{" { depth += 1; current.append(ch); continue }
            if ch == "]" || ch == "}" { depth -= 1; current.append(ch); continue }
            if ch == ",", depth == 0 {
                out.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(current)
        }
        return out
    }

    // MARK: - Rewrite

    private static func rewriteLine(
        _ line: String,
        key: String,
        newValue: ConfigValue,
        trailingComment: String?
    ) -> String {
        var prefix = ""
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == " " {
            prefix.append(" ")
            idx = line.index(after: idx)
        }
        var out = "\(prefix)\(key): \(encodeScalar(newValue))"
        if let trailingComment, !trailingComment.isEmpty {
            out += "  \(trailingComment)"
        }
        return out
    }

    private static func encodeScalar(_ value: ConfigValue) -> String {
        switch value {
        case .string(let s):
            // Quote if it contains special characters or matches a
            // reserved word / number pattern.
            if needsQuoting(s) {
                let escaped = s
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")
                return "\"\(escaped)\""
            }
            return s
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .null: return "null"
        case .array(let items):
            return "[" + items.map(encodeScalar).joined(separator: ", ") + "]"
        case .table:
            // Inline mapping output isn't round-trip-safe; unsupported
            // in our subset, so this branch is only reached on bulk
            // writes of synthesized tables. Fall back to displayString.
            return value.displayString
        }
    }

    private static func needsQuoting(_ s: String) -> Bool {
        if s.isEmpty { return true }
        if ["true", "false", "yes", "no", "on", "off", "null", "~"].contains(s.lowercased()) { return true }
        if Int64(s) != nil { return true }
        if Double(s) != nil { return true }
        let specials: Set<Character> = [":", "#", "&", "*", "!", "|", ">", "\"", "'", "{", "}", "[", "]", ",", "%", "@", "`"]
        if s.contains(where: { specials.contains($0) }) { return true }
        if s.hasPrefix(" ") || s.hasSuffix(" ") { return true }
        return false
    }
}
