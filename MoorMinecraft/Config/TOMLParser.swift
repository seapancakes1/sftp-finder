import Foundation

/// Hand-rolled TOML parser + serializer covering the subset of TOML
/// that Minecraft mod configs (Forge/NeoForge `config/*.toml`) actually
/// use. Supported:
///
/// - Scalars: strings (basic + literal, single-line), bools, ints, floats
/// - Arrays (single- or multi-line) and inline tables: parsed for
///   display but **read-only**
/// - `[section]` headers, dotted headers, quoted header segments, and a
///   trailing comment after the header (`[general] # note`)
/// - Dotted keys (`a.b = 1`)
/// - Comments, LF and CRLF line endings
///
/// **Out of scope** (files containing any of these degrade the whole
/// file to raw-text mode):
/// - Multi-line strings (`"""…"""`, `'''…'''`)
/// - Array-of-tables (`[[name]]`)
/// - Datetimes
///
/// Editing replaces only the bytes of the value token.
public enum TOMLParser {

    public static func parse(path: String, text: String) -> ConfigFile {
        let bytes = Array(text.utf8)
        let lines = ConfigSource.lines(of: bytes)
        var entries: [ConfigEntry] = []
        var warnings: [String] = []
        var currentTable: [String] = []
        var lineIdx = 0

        func unknown(_ why: String) -> ConfigFile {
            ConfigFile(
                path: path,
                format: .unknown,
                entries: [],
                rawText: text,
                parseWarnings: [why]
            )
        }

        while lineIdx < lines.count {
            let line = lines[lineIdx]
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                lineIdx += 1
                continue
            }
            if hasUnsupportedSyntax(trimmed) {
                return unknown("This TOML file uses features Moor can't edit safely (multi-line strings, arrays of tables, or datetimes). Showing it as raw text.")
            }

            // Section header.
            if trimmed.hasPrefix("[") {
                var p = line.start
                while p < line.end, ConfigSource.isSpace(bytes[p]) { p += 1 }
                guard let (parts, after) = parseKeyParts(bytes, from: p + 1, to: line.end, terminator: UInt8(ascii: "]")),
                      restIsBlankOrComment(bytes, from: after, to: line.end) else {
                    return unknown("This TOML file has a section header Moor can't read. Showing it as raw text.")
                }
                currentTable = parts
                lineIdx += 1
                continue
            }

            // key = value
            var p = line.start
            guard let (keyParts, afterKey) = parseKeyParts(bytes, from: p, to: line.end, terminator: UInt8(ascii: "=")) else {
                warnings.append("Line \(lineIdx + 1): couldn't parse as key = value")
                lineIdx += 1
                continue
            }
            p = afterKey
            while p < line.end, ConfigSource.isSpace(bytes[p]) { p += 1 }
            guard p < line.end, let valueEnd = scanValue(bytes, from: p) else {
                warnings.append("Line \(lineIdx + 1): couldn't read the value")
                lineIdx += 1
                continue
            }
            let endLineIdx = ConfigSource.lineIndex(containing: max(p, valueEnd - 1), in: lines)
            let endLine = lines[endLineIdx]
            guard valueEnd <= endLine.end,
                  restIsBlankOrComment(bytes, from: valueEnd, to: endLine.end) else {
                warnings.append("Line \(endLineIdx + 1): unexpected text after value")
                lineIdx = endLineIdx + 1
                continue
            }
            var comment: String?
            var c = valueEnd
            while c < endLine.end, ConfigSource.isSpace(bytes[c]) { c += 1 }
            if c < endLine.end { comment = ConfigSource.string(bytes, c, endLine.end) }

            let token = ConfigSource.string(bytes, p, valueEnd)
            if let value = parseValue(token) {
                let isCompound = token.hasPrefix("[") || token.hasPrefix("{")
                entries.append(ConfigEntry(
                    keyPath: currentTable + keyParts,
                    value: value,
                    originalLineRange: lineIdx..<(endLineIdx + 1),
                    trailingComment: comment,
                    valueByteRange: p..<valueEnd,
                    isEditable: !isCompound,
                    readOnlyReason: isCompound ? "Lists and inline tables aren't editable here; use Raw text." : nil
                ))
            } else {
                warnings.append("Line \(lineIdx + 1): unrecognized value \(token)")
            }
            lineIdx = endLineIdx + 1
        }

        return ConfigFile(
            path: path,
            format: .toml,
            entries: ConfigSource.flagDuplicates(entries),
            rawText: text,
            parseWarnings: warnings
        )
    }

    /// Replaces the value token of each edited key; everything else
    /// (comments, headers, blanks, line endings) stays byte-identical.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .toml else { throw ConfigEditError.wrongFormat(original.format) }
        let bytes = Array(original.rawText.utf8)
        let resolved = try ConfigSource.resolve(original: original, updatedValues: updatedValues)
        var reps: [(range: Range<Int>, text: String)] = []
        for r in resolved {
            let originalToken = ConfigSource.string(bytes, r.range.lowerBound, r.range.upperBound)
            reps.append((r.range, try encodeValue(r.value, key: r.entry.displayKey, originalToken: originalToken)))
        }
        return try ConfigSource.apply(reps, to: bytes)
    }

    // MARK: - Detection of unsupported syntax

    private static func hasUnsupportedSyntax(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix("[[") { return true }
        if trimmed.contains("\"\"\"") || trimmed.contains("'''") { return true }
        // Rough datetime sniff: ISO8601-ish `YYYY-MM-DD...` on the RHS
        // of a `=`. We'd otherwise parse it as a hyphenated int.
        if let eqRange = trimmed.range(of: "=") {
            let rhs = trimmed[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
            if rhs.count >= 10,
               rhs.prefix(10).matches(regex: #"^\d{4}-\d{2}-\d{2}"#) {
                return true
            }
        }
        return false
    }

    // MARK: - Byte scanning

    private static func restIsBlankOrComment(_ b: [UInt8], from: Int, to: Int) -> Bool {
        var p = from
        while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
        return p >= to || b[p] == UInt8(ascii: "#")
    }

    /// Parses `a . "b c" . 'd'` up to `terminator` (consumed) and returns
    /// the parts plus the offset after the terminator.
    private static func parseKeyParts(
        _ b: [UInt8], from: Int, to: Int, terminator: UInt8
    ) -> ([String], Int)? {
        var parts: [String] = []
        var p = from
        while true {
            while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
            guard p < to else { return nil }
            if b[p] == UInt8(ascii: "\"") || b[p] == UInt8(ascii: "'") {
                let quote = b[p]
                var q = p + 1
                while q < to, b[q] != quote {
                    if quote == UInt8(ascii: "\""), b[q] == UInt8(ascii: "\\") { q += 1 }
                    q += 1
                }
                guard q < to else { return nil }
                let inner = ConfigSource.string(b, p + 1, q)
                parts.append(quote == UInt8(ascii: "\"") ? decodeBasicString(inner) : inner)
                p = q + 1
            } else {
                var q = p
                while q < to, isBareKeyByte(b[q]) { q += 1 }
                guard q > p else { return nil }
                parts.append(ConfigSource.string(b, p, q))
                p = q
            }
            while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
            guard p < to else { return nil }
            if b[p] == UInt8(ascii: ".") {
                p += 1
                continue
            }
            if b[p] == terminator { return (parts, p + 1) }
            return nil
        }
    }

    private static func isBareKeyByte(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
            || c == UInt8(ascii: "_") || c == UInt8(ascii: "-")
    }

    /// Returns the offset one past the value starting at `from`, or nil if
    /// it is malformed. Arrays and inline tables may span lines.
    private static func scanValue(_ b: [UInt8], from s: Int) -> Int? {
        guard s < b.count else { return nil }
        let n = b.count
        switch b[s] {
        case UInt8(ascii: "\""):
            var p = s + 1
            while p < n {
                if b[p] == UInt8(ascii: "\\") { p += 2; continue }
                if b[p] == UInt8(ascii: "\"") { return p + 1 }
                if b[p] == 0x0A { return nil }
                p += 1
            }
            return nil
        case UInt8(ascii: "'"):
            var p = s + 1
            while p < n {
                if b[p] == UInt8(ascii: "'") { return p + 1 }
                if b[p] == 0x0A { return nil }
                p += 1
            }
            return nil
        case UInt8(ascii: "["):
            var p = s + 1
            while p < n {
                let c = b[p]
                if c == UInt8(ascii: "]") { return p + 1 }
                if c == UInt8(ascii: "#") {
                    while p < n, b[p] != 0x0A { p += 1 }
                    continue
                }
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == UInt8(ascii: ",") {
                    p += 1
                    continue
                }
                guard let e = scanValue(b, from: p), e > p else { return nil }
                p = e
            }
            return nil
        case UInt8(ascii: "{"):
            var p = s + 1
            while p < n {
                let c = b[p]
                if c == UInt8(ascii: "}") { return p + 1 }
                if c == 0x0A { return nil }
                if c == 0x20 || c == 0x09 || c == 0x0D || c == UInt8(ascii: ",") {
                    p += 1
                    continue
                }
                // key
                if c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") {
                    guard let e = scanValue(b, from: p) else { return nil }
                    p = e
                } else {
                    while p < n, isBareKeyByte(b[p]) || b[p] == UInt8(ascii: ".") { p += 1 }
                }
                while p < n, ConfigSource.isSpace(b[p]) { p += 1 }
                guard p < n, b[p] == UInt8(ascii: "=") else { return nil }
                p += 1
                while p < n, ConfigSource.isSpace(b[p]) { p += 1 }
                guard let e = scanValue(b, from: p), e > p else { return nil }
                p = e
            }
            return nil
        default:
            var p = s
            while p < n {
                let c = b[p]
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == UInt8(ascii: "#")
                    || c == UInt8(ascii: ",") || c == UInt8(ascii: "]") || c == UInt8(ascii: "}") {
                    break
                }
                p += 1
            }
            return p > s ? p : nil
        }
    }

    // MARK: - Value parsing

    private static func parseValue(_ raw: String) -> ConfigValue? {
        if raw.isEmpty { return nil }
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
            return .string(decodeBasicString(String(raw.dropFirst().dropLast())))
        }
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            return .string(String(raw.dropFirst().dropLast()))
        }
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            return parseArray(raw)
        }
        if raw.hasPrefix("{") && raw.hasSuffix("}") {
            return .string(raw)
        }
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
        var inComment = false
        var escaped = false
        var quote: Character = "\""
        for ch in inner {
            if inComment {
                // Comments run to the end of the line (multi-line arrays).
                if ch == "\n" || ch == "\r\n" { inComment = false; current.append("\n") }
                continue
            }
            if inString {
                current.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" && quote == "\"" {
                    escaped = true
                } else if ch == quote {
                    inString = false
                }
                continue
            }
            if ch == "#" {
                inComment = true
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
                let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if let v = parseValue(piece) { items.append(v) }
                current = ""
                continue
            }
            current.append(ch)
        }
        let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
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
                case "b": out.append("\u{08}")
                case "f": out.append("\u{0C}")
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

    private static func encodeValue(
        _ value: ConfigValue, key: String, originalToken: String
    ) throws -> String {
        switch value {
        case .string(let s):
            // Keep literal-string style when it can express the value.
            if originalToken.hasPrefix("'"),
               !s.contains("'"),
               !s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                return "'\(s)'"
            }
            var escaped = ""
            for u in s.unicodeScalars {
                switch u {
                case "\\": escaped += "\\\\"
                case "\"": escaped += "\\\""
                case "\n": escaped += "\\n"
                case "\r": escaped += "\\r"
                case "\t": escaped += "\\t"
                default:
                    if u.value < 0x20 || u.value == 0x7F {
                        escaped += String(format: "\\u%04X", u.value)
                    } else {
                        escaped.unicodeScalars.append(u)
                    }
                }
            }
            return "\"\(escaped)\""
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .null, .array, .table:
            throw ConfigEditError.unsupportedValue(key: key, reason: "only single values can be written.")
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
