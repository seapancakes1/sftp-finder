import Foundation

/// Hand-rolled YAML parser + serializer targeting the subset actually
/// used by Paper / Bukkit / Spigot / common plugin configs:
///
/// - Block mappings via indentation, including sequences of maps
///   (`- name: x` items get index path segments: `worlds.0.name`)
/// - Block sequences of scalars (`- a`)
/// - Scalars: bare, single-quoted, double-quoted; bools, ints, floats
/// - Line comments (`#` at line start or after whitespace)
/// - LF and CRLF line endings
///
/// Entries that exist but can't be edited safely are surfaced
/// **read-only**: flow collections (`[a, b]`, `{a: 1}`), block scalars
/// (`|`, `>`), `null` values, and duplicate keys.
///
/// Files using any of these degrade the whole file to raw-text mode
/// (`format == .unknown`) because they change how other lines must be
/// read: anchors (`&x`), aliases (`*x`), merge keys (`<<`), tags (`!x`),
/// multi-document files, tab indentation, multi-line plain/quoted
/// scalars, nested `- - x` sequences, complex keys.
///
/// Editing replaces only the bytes of the value token; indentation,
/// quoting style, comments and line endings are untouched.
public enum YAMLParser {

    private struct Degrade: Error { let reason: String }

    private enum FrameKind { case map, seq }
    private struct Frame {
        var kind: FrameKind
        var indent: Int
        var path: [String]
        var seqCount = 0
    }
    private struct Pending {
        var isMapKey: Bool
        var indent: Int
        var path: [String]
    }

    private static let rawWarning = "This YAML file uses features Moor can't edit safely (anchors, multi-line strings, or unusual structure). Showing it as raw text."

    public static func parse(path: String, text: String) -> ConfigFile {
        func unknown(_ why: String) -> ConfigFile {
            ConfigFile(path: path, format: .unknown, entries: [], rawText: text, parseWarnings: [why])
        }
        if text.hasPrefix("---") || text.contains("\n---") || text.hasPrefix("%") {
            return unknown(rawWarning)
        }
        do {
            let entries = try parseStructured(text)
            return ConfigFile(
                path: path,
                format: .yaml,
                entries: ConfigSource.flagDuplicates(entries),
                rawText: text,
                parseWarnings: []
            )
        } catch {
            return unknown(rawWarning)
        }
    }

    // MARK: - Structure walk

    private static func parseStructured(_ text: String) throws -> [ConfigEntry] {
        let b = Array(text.utf8)
        let lines = ConfigSource.lines(of: b)
        var entries: [ConfigEntry] = []
        var stack: [Frame] = []
        var pending: Pending?
        var started = false
        var i = 0

        func isBlank(_ l: SourceLine) -> Bool {
            var p = l.start
            while p < l.end { if !ConfigSource.isSpace(b[p]) { return false }; p += 1 }
            return true
        }
        func leadingSpaces(_ l: SourceLine) -> Int {
            var n = 0
            while l.start + n < l.end, b[l.start + n] == 0x20 { n += 1 }
            return n
        }

        /// Handles the value region of a key line / dash scalar starting at `from`.
        func handleValue(path: [String], from: Int, to: Int, parentColumn: Int) throws {
            var vs = from
            while vs < to, b[vs] == 0x20 { vs += 1 }
            if vs >= to || b[vs] == UInt8(ascii: "#") {
                pending = Pending(isMapKey: true, indent: parentColumn, path: path)
                i += 1
                return
            }
            let first = b[vs]
            if first == 0x09 { throw Degrade(reason: "tab") }
            if first == UInt8(ascii: "&") || first == UInt8(ascii: "*") || first == UInt8(ascii: "!")
                || first == UInt8(ascii: "@") || first == UInt8(ascii: "`") {
                throw Degrade(reason: "anchor/alias/tag")
            }
            if first == UInt8(ascii: "[") || first == UInt8(ascii: "{") {
                guard let end = scanFlow(b, from: vs) else { throw Degrade(reason: "flow") }
                let endLineIdx = ConfigSource.lineIndex(containing: end - 1, in: lines)
                let endLine = lines[endLineIdx]
                guard end <= endLine.end, restIsBlankOrComment(b, from: end, to: endLine.end) else {
                    throw Degrade(reason: "text after flow")
                }
                let token = ConfigSource.string(b, vs, end)
                let value: ConfigValue = (first == UInt8(ascii: "[") && endLineIdx == i)
                    ? (parseFlowSeq(token) ?? .string(token))
                    : .string(token)
                entries.append(ConfigEntry(
                    keyPath: path,
                    value: value,
                    originalLineRange: i..<(endLineIdx + 1),
                    trailingComment: comment(b, from: end, to: endLine.end),
                    valueByteRange: vs..<end,
                    isEditable: false,
                    readOnlyReason: "Inline lists and maps aren't editable here; use Raw text."
                ))
                i = endLineIdx + 1
                return
            }
            guard let scan = scanScalar(b, from: vs, to: to) else { throw Degrade(reason: "scalar") }
            let token = ConfigSource.string(b, vs, scan.end)
            if (first == UInt8(ascii: "|") || first == UInt8(ascii: ">")), isBlockHeader(token) {
                var j = i + 1
                var collected: [String] = []
                while j < lines.count {
                    let l = lines[j]
                    if isBlank(l) { collected.append(""); j += 1; continue }
                    if leadingSpaces(l) > parentColumn {
                        collected.append(l.text.trimmingCharacters(in: .whitespaces))
                        j += 1
                    } else {
                        break
                    }
                }
                entries.append(ConfigEntry(
                    keyPath: path,
                    value: .string(collected.joined(separator: "\n").trimmingCharacters(in: .newlines)),
                    originalLineRange: i..<j,
                    trailingComment: nil,
                    valueByteRange: vs..<scan.end,
                    isEditable: false,
                    readOnlyReason: "Multi-line text blocks aren't editable here; use Raw text."
                ))
                i = j
                return
            }
            let value = parseScalar(token)
            let isNull: Bool = { if case .null = value { return true } else { return false } }()
            entries.append(ConfigEntry(
                keyPath: path,
                value: value,
                originalLineRange: i..<(i + 1),
                trailingComment: scan.commentStart.map { ConfigSource.string(b, $0, to) },
                valueByteRange: vs..<scan.end,
                isEditable: !isNull,
                readOnlyReason: isNull ? "Empty (null) values aren't editable here; use Raw text." : nil
            ))
            i += 1
        }

        while i < lines.count {
            let line = lines[i]
            if isBlank(line) { i += 1; continue }
            let indent = leadingSpaces(line)
            let p = line.start + indent
            let to = line.end
            if b[p] == UInt8(ascii: "#") { i += 1; continue }
            if b[p] == 0x09 { throw Degrade(reason: "tab indentation") }

            if isDash(b, at: p, to: to) {
                if let pd = pending {
                    if pd.isMapKey && indent >= pd.indent {
                        stack.append(Frame(kind: .seq, indent: indent, path: pd.path))
                    } else if !pd.isMapKey && indent > pd.indent {
                        throw Degrade(reason: "nested sequence")
                    }
                    pending = nil
                }
                while let top = stack.last, top.indent > indent { stack.removeLast() }
                guard let top = stack.last, top.kind == .seq, top.indent == indent else {
                    throw Degrade(reason: "unexpected sequence item")
                }
                started = true
                let idx = top.seqCount
                stack[stack.count - 1].seqCount += 1
                let itemPath = top.path + [String(idx)]
                var q = p + 1
                while q < to, b[q] == 0x20 { q += 1 }
                if q >= to || b[q] == UInt8(ascii: "#") {
                    pending = Pending(isMapKey: false, indent: indent, path: itemPath)
                    i += 1
                    continue
                }
                if b[q] == 0x09 || isDash(b, at: q, to: to) { throw Degrade(reason: "nested sequence") }
                let col = q - line.start
                if let (key, colon) = findKey(b, from: q, to: to) {
                    if key == "<<" { throw Degrade(reason: "merge key") }
                    stack.append(Frame(kind: .map, indent: col, path: itemPath))
                    try handleValue(path: itemPath + [key], from: colon + 1, to: to, parentColumn: col)
                } else {
                    try handleValue(path: itemPath, from: q, to: to, parentColumn: indent)
                }
                continue
            }

            // Mapping key line.
            var consumedPending = false
            if let pd = pending {
                if indent > pd.indent {
                    stack.append(Frame(kind: .map, indent: indent, path: pd.path))
                    consumedPending = true
                }
                pending = nil
            }
            if !consumedPending {
                while let top = stack.last,
                      top.indent > indent || (top.indent == indent && top.kind == .seq) {
                    stack.removeLast()
                }
            }
            if stack.isEmpty {
                guard !started else { throw Degrade(reason: "dedent below root") }
                stack.append(Frame(kind: .map, indent: indent, path: []))
            }
            started = true
            guard let top = stack.last, top.kind == .map, top.indent == indent else {
                throw Degrade(reason: "inconsistent indentation")
            }
            guard let (key, colon) = findKey(b, from: p, to: to) else {
                throw Degrade(reason: "not a key")
            }
            if key == "<<" { throw Degrade(reason: "merge key") }
            try handleValue(path: top.path + [key], from: colon + 1, to: to, parentColumn: indent)
        }
        return entries
    }

    // MARK: - Rewrite

    /// Replaces the value token of each edited key. Throws if a key is
    /// missing, read-only, or its new value can't be written.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .yaml else { throw ConfigEditError.wrongFormat(original.format) }
        let bytes = Array(original.rawText.utf8)
        let resolved = try ConfigSource.resolve(original: original, updatedValues: updatedValues)
        var reps: [(range: Range<Int>, text: String)] = []
        for r in resolved {
            let token = ConfigSource.string(bytes, r.range.lowerBound, r.range.upperBound)
            reps.append((r.range, try encodeScalar(r.value, key: r.entry.displayKey, originalToken: token)))
        }
        return try ConfigSource.apply(reps, to: bytes)
    }

    // MARK: - Byte scanning

    private static func isDash(_ b: [UInt8], at p: Int, to: Int) -> Bool {
        b[p] == UInt8(ascii: "-") && (p + 1 >= to || ConfigSource.isSpace(b[p + 1]))
    }

    private static func restIsBlankOrComment(_ b: [UInt8], from: Int, to: Int) -> Bool {
        var p = from
        while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
        return p >= to || (b[p] == UInt8(ascii: "#") && (p > from || from == 0 || ConfigSource.isSpace(b[from - 1])))
    }

    private static func comment(_ b: [UInt8], from: Int, to: Int) -> String? {
        var p = from
        while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
        return p < to ? ConfigSource.string(b, p, to) : nil
    }

    /// Finds `key:` at the start of `from..<to`. Returns the decoded key
    /// and the offset of the colon.
    private static func findKey(_ b: [UInt8], from: Int, to: Int) -> (String, Int)? {
        guard from < to else { return nil }
        let first = b[from]
        if first == UInt8(ascii: "[") || first == UInt8(ascii: "{") || first == UInt8(ascii: "*")
            || first == UInt8(ascii: "&") || first == UInt8(ascii: "!") || first == UInt8(ascii: "|")
            || first == UInt8(ascii: ">") || first == UInt8(ascii: "?") {
            return nil
        }
        if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") {
            guard let close = closingQuote(b, open: from, to: to) else { return nil }
            var p = close + 1
            while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
            guard p < to, b[p] == UInt8(ascii: ":"), p + 1 >= to || ConfigSource.isSpace(b[p + 1]) else {
                return nil
            }
            let inner = ConfigSource.string(b, from + 1, close)
            let key = first == UInt8(ascii: "\"")
                ? unescapeDoubleQuoted(inner)
                : inner.replacingOccurrences(of: "''", with: "'")
            return (key, p)
        }
        var p = from
        while p < to {
            if b[p] == UInt8(ascii: ":"), p + 1 >= to || ConfigSource.isSpace(b[p + 1]) {
                let key = ConfigSource.string(b, from, p).trimmingCharacters(in: .whitespaces)
                return key.isEmpty ? nil : (key, p)
            }
            if b[p] == UInt8(ascii: "#"), p > from, ConfigSource.isSpace(b[p - 1]) { return nil }
            p += 1
        }
        return nil
    }

    /// Offset of the quote closing the one at `open`, within `open..<to`.
    private static func closingQuote(_ b: [UInt8], open: Int, to: Int) -> Int? {
        let quote = b[open]
        var q = open + 1
        while q < to {
            if quote == UInt8(ascii: "\"") {
                if b[q] == UInt8(ascii: "\\") { q += 2; continue }
                if b[q] == quote { return q }
            } else if b[q] == quote {
                if q + 1 < to, b[q + 1] == quote { q += 2; continue }
                return q
            }
            q += 1
        }
        return nil
    }

    /// Scans a non-flow scalar starting at `from`. `end` is one past the
    /// token (trailing spaces excluded); `commentStart` is the `#`.
    private static func scanScalar(_ b: [UInt8], from: Int, to: Int) -> (end: Int, commentStart: Int?)? {
        let first = b[from]
        if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") {
            guard let close = closingQuote(b, open: from, to: to) else { return nil }
            let end = close + 1
            var p = end
            while p < to, ConfigSource.isSpace(b[p]) { p += 1 }
            if p >= to { return (end, nil) }
            if b[p] == UInt8(ascii: "#"), p > end { return (end, p) }
            return nil
        }
        var commentStart: Int?
        var p = from
        while p < to {
            if b[p] == UInt8(ascii: "#"), p > from, ConfigSource.isSpace(b[p - 1]) {
                commentStart = p
                break
            }
            p += 1
        }
        var end = commentStart ?? to
        while end > from, ConfigSource.isSpace(b[end - 1]) { end -= 1 }
        return end > from ? (end, commentStart) : nil
    }

    /// End (exclusive) of the flow collection starting at `from`, which
    /// may span lines. Quotes only open at token boundaries so
    /// apostrophes inside bare words don't confuse the scan.
    private static func scanFlow(_ b: [UInt8], from: Int) -> Int? {
        var depth = 0
        var p = from
        var inDouble = false
        var inSingle = false
        while p < b.count {
            let c = b[p]
            if inDouble {
                if c == UInt8(ascii: "\\") { p += 2; continue }
                if c == UInt8(ascii: "\"") { inDouble = false }
            } else if inSingle {
                if c == UInt8(ascii: "'") {
                    if p + 1 < b.count, b[p + 1] == UInt8(ascii: "'") { p += 2; continue }
                    inSingle = false
                }
            } else {
                let prev: UInt8 = p > from ? b[p - 1] : UInt8(ascii: "[")
                let atBoundary = [UInt8(ascii: "["), UInt8(ascii: "{"), UInt8(ascii: ","),
                                  UInt8(ascii: ":"), 0x20, 0x09, 0x0A].contains(prev)
                if c == UInt8(ascii: "\""), atBoundary { inDouble = true }
                else if c == UInt8(ascii: "'"), atBoundary { inSingle = true }
                else if c == UInt8(ascii: "#"), prev == 0x20 || prev == 0x0A {
                    while p < b.count, b[p] != 0x0A { p += 1 }
                    continue
                } else if c == UInt8(ascii: "[") || c == UInt8(ascii: "{") {
                    depth += 1
                } else if c == UInt8(ascii: "]") || c == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 { return p + 1 }
                }
            }
            p += 1
        }
        return nil
    }

    private static func isBlockHeader(_ token: String) -> Bool {
        guard let first = token.first, first == "|" || first == ">" else { return false }
        return token.dropFirst().allSatisfy { "+-0123456789".contains($0) }
    }

    // MARK: - Value parsing

    private static func parseFlowSeq(_ raw: String) -> ConfigValue? {
        guard raw.hasPrefix("["), raw.hasSuffix("]") else { return nil }
        let inner = String(raw.dropFirst().dropLast())
        return .array(splitFlow(inner).map(parseScalar))
    }

    private static func parseScalar(_ raw: String) -> ConfigValue {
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
        if let d = Double(trimmed), !trimmed.lowercased().contains("x"), trimmed.first.map({ $0.isNumber || $0 == "-" || $0 == "+" || $0 == "." }) == true {
            return .double(d)
        }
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

    // MARK: - Encoding

    private static func encodeScalar(
        _ value: ConfigValue, key: String, originalToken: String
    ) throws -> String {
        switch value {
        case .string(let s):
            let hasControl = s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            if originalToken.hasPrefix("'"), !hasControl {
                return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
            }
            if originalToken.hasPrefix("\"") || needsQuoting(s) {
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
            }
            return s
        case .bool(let b):
            switch originalToken.lowercased() {
            case "yes", "no": return b ? "yes" : "no"
            case "on", "off": return b ? "on" : "off"
            default: return b ? "true" : "false"
            }
        case .int(let n): return String(n)
        case .double(let d):
            guard d.isFinite else {
                throw ConfigEditError.unsupportedValue(key: key, reason: "infinite and NaN numbers can't be written.")
            }
            return String(d)
        case .null, .array, .table:
            throw ConfigEditError.unsupportedValue(key: key, reason: "only single values can be written.")
        }
    }

    private static func needsQuoting(_ s: String) -> Bool {
        if s.isEmpty { return true }
        if ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"].contains(s.lowercased()) { return true }
        if s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return true }
        if s.hasPrefix(" ") || s.hasSuffix(" ") { return true }
        // Anything that could read as a number, date or indicator.
        if let first = s.first, first.isNumber || "+-.?".contains(first) { return true }
        if Int64(s) != nil || Double(s) != nil { return true }
        let specials: Set<Character> = [":", "#", "&", "*", "!", "|", ">", "\"", "'", "{", "}", "[", "]", ",", "%", "@", "`", "\\"]
        return s.contains(where: { specials.contains($0) })
    }
}
