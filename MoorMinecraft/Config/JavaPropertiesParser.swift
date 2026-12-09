import Foundation

/// Parser + serializer for `.properties` files (server.properties,
/// eula.txt, fabric-server-launcher.properties), following
/// `java.util.Properties` rules:
///
/// - A line is a comment only when its first non-whitespace character is
///   `#` or `!`. A `#` anywhere else is part of the value (there are no
///   trailing comments in this format).
/// - `key=value`, `key:value` or `key value`; whitespace around the
///   separator is skipped.
/// - A line ending in an odd number of backslashes continues on the next
///   line (leading whitespace of the continuation is dropped).
/// - `\n \t \r \\ \uXXXX` and `\<any>` (e.g. `\:`, `\=`, `\#`) escapes.
///
/// Editing replaces only the bytes of the value (all of its physical
/// lines when it was continued); keys, separators, comments, blank lines
/// and line endings (LF or CRLF) are never touched.
public enum JavaPropertiesParser {

    public static func parse(path: String, text: String) -> ConfigFile {
        let bytes = Array(text.utf8)
        let lines = ConfigSource.lines(of: bytes)
        var entries: [ConfigEntry] = []
        var warnings: [String] = []
        var i = 0
        while i < lines.count {
            let first = lines[i]
            // First non-whitespace byte (space, tab, form feed).
            var p = first.start
            while p < first.end, isWhitespace(bytes[p]) { p += 1 }
            if p >= first.end || bytes[p] == UInt8(ascii: "#") || bytes[p] == UInt8(ascii: "!") {
                i += 1
                continue
            }

            // Assemble the logical line, remembering each byte's source offset.
            var logical: [UInt8] = []
            var offsets: [Int] = []
            var segStart = p
            var lineCount = 1
            var lastLine = first
            while true {
                var segEnd = lastLine.end
                let continues = endsWithOddBackslash(bytes, from: segStart, to: segEnd)
                    && i + lineCount < lines.count
                if continues { segEnd -= 1 }
                var q = segStart
                while q < segEnd {
                    logical.append(bytes[q])
                    offsets.append(q)
                    q += 1
                }
                guard continues else { break }
                lastLine = lines[i + lineCount]
                lineCount += 1
                var s = lastLine.start
                while s < lastLine.end, isWhitespace(bytes[s]) { s += 1 }
                segStart = s
            }

            let split = splitKeyValue(logical)
            let keyString = ConfigSource.string(logical, 0, split.keyEnd)
            let key = decodeEscapes(keyString)
            let valueSource: Int
            if split.valueStart < logical.count {
                valueSource = offsets[split.valueStart]
            } else {
                valueSource = lastLine.end
            }
            let rawValue = ConfigSource.string(logical, split.valueStart, logical.count)
            let decoded = decodeEscapes(rawValue)
            let inferred = inferValue(decoded.trimmingCharacters(in: .whitespaces))
            if split.hasSeparator {
                entries.append(ConfigEntry(
                    keyPath: [key],
                    value: inferred,
                    originalLineRange: i..<(i + lineCount),
                    trailingComment: nil,
                    valueByteRange: valueSource..<max(valueSource, lastLine.end)
                ))
            } else {
                entries.append(ConfigEntry(
                    keyPath: [key],
                    value: .string(""),
                    originalLineRange: i..<(i + lineCount),
                    trailingComment: nil,
                    valueByteRange: nil,
                    isEditable: false,
                    readOnlyReason: "This line has a key but no \"=\" separator."
                ))
                warnings.append("Line \(i + 1): key without a value")
            }
            i += lineCount
        }
        return ConfigFile(
            path: path,
            format: .javaProperties,
            entries: ConfigSource.flagDuplicates(entries),
            rawText: text,
            parseWarnings: warnings
        )
    }

    /// Replaces the value bytes of each edited key. Throws if a key is
    /// missing, read-only, or its new value can't be written.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .javaProperties else {
            throw ConfigEditError.wrongFormat(original.format)
        }
        let resolved = try ConfigSource.resolve(original: original, updatedValues: updatedValues)
        let reps = resolved.map { (range: $0.range, text: encodePropertiesValue($0.value)) }
        return try ConfigSource.apply(reps, to: Array(original.rawText.utf8))
    }

    // MARK: - Helpers

    private static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0C
    }

    /// True when `bytes[from..<to]` ends with an odd number of backslashes.
    private static func endsWithOddBackslash(_ bytes: [UInt8], from: Int, to: Int) -> Bool {
        var count = 0
        var p = to - 1
        while p >= from, bytes[p] == UInt8(ascii: "\\") {
            count += 1
            p -= 1
        }
        return count % 2 == 1
    }

    /// Splits a logical line (starting at its first non-whitespace byte).
    /// The key ends at the first unescaped `=`, `:` or whitespace.
    private static func splitKeyValue(
        _ b: [UInt8]
    ) -> (keyEnd: Int, valueStart: Int, hasSeparator: Bool) {
        var p = 0
        var escaped = false
        while p < b.count {
            let ch = b[p]
            if escaped {
                escaped = false
            } else if ch == UInt8(ascii: "\\") {
                escaped = true
            } else if ch == UInt8(ascii: "=") || ch == UInt8(ascii: ":") || isWhitespace(ch) {
                break
            }
            p += 1
        }
        let keyEnd = p
        var q = p
        while q < b.count, isWhitespace(b[q]) { q += 1 }
        var hasSeparator = false
        if q < b.count, b[q] == UInt8(ascii: "=") || b[q] == UInt8(ascii: ":") {
            hasSeparator = true
            q += 1
            while q < b.count, isWhitespace(b[q]) { q += 1 }
        } else if keyEnd == b.count {
            // Key only, nothing after.
            return (keyEnd, b.count, false)
        } else {
            // `key value` form (whitespace separator).
            hasSeparator = true
        }
        return (keyEnd, q, hasSeparator)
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
                case "f": out.append("\u{0C}"); i = s.index(i, offsetBy: 2)
                case "u":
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
                    // `\\`, `\=`, `\:`, `\#`, `\!`, `\ ` ... → the char itself.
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

    /// Escapes a value for writing. `=`, `:`, `#` and `!` need no escape
    /// inside a value. Leading whitespace is escaped because the reader
    /// would skip it. Non-ASCII is written as raw UTF-8.
    // TODO: java.util.Properties.load(InputStream) reads ISO-8859-1; if a
    // server turns out to need `\uXXXX` for non-ASCII, escape it here.
    private static func encodePropertiesValue(_ value: ConfigValue) -> String {
        switch value {
        case .string(let s):
            var out = ""
            var atStart = true
            for ch in s.unicodeScalars {
                switch ch {
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case " ":
                    out += atStart ? "\\ " : " "
                default:
                    out.unicodeScalars.append(ch)
                }
                if ch != " " { atStart = false }
            }
            return out
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .null: return ""
        case .array, .table:
            // Callers (`ConfigSource.coerce`) reject these before here.
            return value.displayString
        }
    }

    // MARK: - Scalar inference

    /// Booleans and ints are recognised; everything else stays a string
    /// (`motd=1.21` is a name, not a float).
    private static func inferValue(_ raw: String) -> ConfigValue {
        let lower = raw.lowercased()
        if lower == "true" { return .bool(true) }
        if lower == "false" { return .bool(false) }
        if let n = Int64(raw) { return .int(n) }
        return .string(raw)
    }
}
