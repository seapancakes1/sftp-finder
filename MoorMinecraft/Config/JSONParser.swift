import Foundation

/// Parser + serializer for `.json` and `.json5` files.
///
/// A small byte-offset-aware reader (comments, trailing commas, single
/// quotes, unquoted keys, hex/`+`/`.5` numbers, line continuations) walks
/// the document and records the exact byte range of every value. An edit
/// replaces only that range, so comments, key order, indentation, commas
/// and line endings are never touched. Plain `.json` is first validated
/// with `JSONSerialization` so invalid files degrade to raw text.
///
/// Entries come out in source order. Nested objects flatten into dotted
/// key paths; arrays of objects flatten with index segments
/// (`items.0.name`). Arrays of scalars appear as one **read-only** entry;
/// `null` values are read-only too, as are duplicate keys.
public enum JSONParser {

    public static func parse(path: String, text: String, format: ConfigFormat) -> ConfigFile {
        func unknown(_ why: String) -> ConfigFile {
            ConfigFile(path: path, format: .unknown, entries: [], rawText: text, parseWarnings: [why])
        }
        let bytes = Array(text.utf8)
        if format == .json {
            guard (try? JSONSerialization.jsonObject(with: Data(bytes), options: [.fragmentsAllowed])) != nil else {
                return unknown("Moor couldn't parse this JSON file. Showing it as raw text.")
            }
        }
        var reader = Reader(b: bytes)
        let root: Node
        do {
            root = try reader.readDocument()
        } catch {
            return unknown("Moor couldn't parse this JSON file. Showing it as raw text.")
        }
        let lines = ConfigSource.lines(of: bytes)
        var entries: [ConfigEntry] = []
        flatten(root, path: [], bytes: bytes, lines: lines, into: &entries)
        return ConfigFile(
            path: path,
            format: format,
            entries: ConfigSource.flagDuplicates(entries),
            rawText: text,
            parseWarnings: []
        )
    }

    /// Replaces the value token of each edited key; everything else stays
    /// byte-identical. Throws if a key is missing, read-only, or its new
    /// value can't be written.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> String {
        guard !updatedValues.isEmpty else { return original.rawText }
        guard original.format == .json || original.format == .json5 else {
            throw ConfigEditError.wrongFormat(original.format)
        }
        let bytes = Array(original.rawText.utf8)
        let resolved = try ConfigSource.resolve(original: original, updatedValues: updatedValues)
        var reps: [(range: Range<Int>, text: String)] = []
        for r in resolved {
            let token = ConfigSource.string(bytes, r.range.lowerBound, r.range.upperBound)
            reps.append((r.range, try encodeJSON(r.value, key: r.entry.displayKey, singleQuoted: token.hasPrefix("'"))))
        }
        return try ConfigSource.apply(reps, to: bytes)
    }

    // MARK: - Tree

    private struct Node {
        enum Kind {
            case object([(key: String, node: Node)])
            case array([Node])
            case scalar(ConfigValue)
        }
        var kind: Kind
        var range: Range<Int>
    }

    private static func flatten(
        _ node: Node,
        path: [String],
        bytes: [UInt8],
        lines: [SourceLine],
        into out: inout [ConfigEntry]
    ) {
        func lineRange(_ r: Range<Int>) -> Range<Int> {
            let a = ConfigSource.lineIndex(containing: r.lowerBound, in: lines)
            let z = ConfigSource.lineIndex(containing: max(r.lowerBound, r.upperBound - 1), in: lines)
            return a..<(z + 1)
        }
        switch node.kind {
        case .object(let pairs):
            for pair in pairs {
                flatten(pair.node, path: path + [pair.key], bytes: bytes, lines: lines, into: &out)
            }
        case .array(let items):
            var scalars: [ConfigValue] = []
            for item in items {
                if case .scalar(let v) = item.kind { scalars.append(v) }
            }
            if scalars.count == items.count {
                out.append(ConfigEntry(
                    keyPath: path,
                    value: .array(scalars),
                    originalLineRange: lineRange(node.range),
                    valueByteRange: node.range,
                    isEditable: false,
                    readOnlyReason: "Lists aren't editable here; use Raw text."
                ))
            } else {
                for (idx, item) in items.enumerated() {
                    flatten(item, path: path + [String(idx)], bytes: bytes, lines: lines, into: &out)
                }
            }
        case .scalar(let v):
            let isNull: Bool = { if case .null = v { return true } else { return false } }()
            out.append(ConfigEntry(
                keyPath: path,
                value: v,
                originalLineRange: lineRange(node.range),
                valueByteRange: node.range,
                isEditable: !isNull,
                readOnlyReason: isNull ? "Null values aren't editable here; use Raw text." : nil
            ))
        }
    }

    // MARK: - Reader

    private struct ParseError: Error {}

    private struct Reader {
        let b: [UInt8]
        var p = 0

        init(b: [UInt8]) { self.b = b }

        mutating func readDocument() throws -> Node {
            if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { p = 3 }
            let node = try readValue(depth: 0)
            try skipTrivia()
            guard p == b.count else { throw ParseError() }
            return node
        }

        mutating func skipTrivia() throws {
            while p < b.count {
                let c = b[p]
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B || c == 0x0C {
                    p += 1
                } else if c == UInt8(ascii: "/"), p + 1 < b.count, b[p + 1] == UInt8(ascii: "/") {
                    while p < b.count, b[p] != 0x0A { p += 1 }
                } else if c == UInt8(ascii: "/"), p + 1 < b.count, b[p + 1] == UInt8(ascii: "*") {
                    p += 2
                    var closed = false
                    while p + 1 < b.count {
                        if b[p] == UInt8(ascii: "*"), b[p + 1] == UInt8(ascii: "/") {
                            p += 2
                            closed = true
                            break
                        }
                        p += 1
                    }
                    guard closed else { throw ParseError() }
                } else {
                    return
                }
            }
        }

        mutating func readValue(depth: Int) throws -> Node {
            guard depth < 200 else { throw ParseError() }
            try skipTrivia()
            guard p < b.count else { throw ParseError() }
            let start = p
            switch b[p] {
            case UInt8(ascii: "{"):
                p += 1
                var pairs: [(key: String, node: Node)] = []
                while true {
                    try skipTrivia()
                    guard p < b.count else { throw ParseError() }
                    if b[p] == UInt8(ascii: "}") { p += 1; break }
                    let key = try readKey()
                    try skipTrivia()
                    guard p < b.count, b[p] == UInt8(ascii: ":") else { throw ParseError() }
                    p += 1
                    let value = try readValue(depth: depth + 1)
                    pairs.append((key, value))
                    try skipTrivia()
                    guard p < b.count else { throw ParseError() }
                    if b[p] == UInt8(ascii: ",") { p += 1 }
                    else if b[p] != UInt8(ascii: "}") { throw ParseError() }
                }
                return Node(kind: .object(pairs), range: start..<p)
            case UInt8(ascii: "["):
                p += 1
                var items: [Node] = []
                while true {
                    try skipTrivia()
                    guard p < b.count else { throw ParseError() }
                    if b[p] == UInt8(ascii: "]") { p += 1; break }
                    items.append(try readValue(depth: depth + 1))
                    try skipTrivia()
                    guard p < b.count else { throw ParseError() }
                    if b[p] == UInt8(ascii: ",") { p += 1 }
                    else if b[p] != UInt8(ascii: "]") { throw ParseError() }
                }
                return Node(kind: .array(items), range: start..<p)
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                let s = try readString()
                return Node(kind: .scalar(.string(s)), range: start..<p)
            default:
                let token = try readBareToken()
                return Node(kind: .scalar(try interpret(token)), range: start..<p)
            }
        }

        mutating func readKey() throws -> String {
            guard p < b.count else { throw ParseError() }
            if b[p] == UInt8(ascii: "\"") || b[p] == UInt8(ascii: "'") { return try readString() }
            let start = p
            while p < b.count, isIdentifierByte(b[p]) { p += 1 }
            guard p > start else { throw ParseError() }
            return ConfigSource.string(b, start, p)
        }

        func isIdentifierByte(_ c: UInt8) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                || c == UInt8(ascii: "_") || c == UInt8(ascii: "$") || c >= 0x80
        }

        mutating func readBareToken() throws -> String {
            let start = p
            while p < b.count {
                let c = b[p]
                if isIdentifierByte(c) || c == UInt8(ascii: "+") || c == UInt8(ascii: "-") || c == UInt8(ascii: ".") {
                    p += 1
                } else {
                    break
                }
            }
            guard p > start else { throw ParseError() }
            return ConfigSource.string(b, start, p)
        }

        func interpret(_ token: String) throws -> ConfigValue {
            switch token {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            case "Infinity", "+Infinity": return .double(.infinity)
            case "-Infinity": return .double(-.infinity)
            case "NaN", "+NaN", "-NaN": return .double(.nan)
            default: break
            }
            let lower = token.lowercased()
            if lower.hasPrefix("0x") || lower.hasPrefix("-0x") || lower.hasPrefix("+0x") {
                let neg = lower.hasPrefix("-")
                let digits = lower.drop(while: { $0 == "-" || $0 == "+" }).dropFirst(2)
                if let n = Int64(digits, radix: 16) { return .int(neg ? -n : n) }
                throw ParseError()
            }
            if let n = Int64(token) { return .int(n) }
            if let d = Double(token), token.first.map({ $0.isNumber || $0 == "-" || $0 == "+" || $0 == "." }) == true {
                return .double(d)
            }
            throw ParseError()
        }

        mutating func readString() throws -> String {
            let quote = b[p]
            p += 1
            var out: [UInt8] = []
            while p < b.count {
                let c = b[p]
                if c == quote { p += 1; return String(decoding: out, as: UTF8.self) }
                if c == 0x0A || c == 0x0D { throw ParseError() }
                if c == UInt8(ascii: "\\") {
                    p += 1
                    guard p < b.count else { throw ParseError() }
                    let e = b[p]
                    switch e {
                    case UInt8(ascii: "n"): out.append(0x0A); p += 1
                    case UInt8(ascii: "t"): out.append(0x09); p += 1
                    case UInt8(ascii: "r"): out.append(0x0D); p += 1
                    case UInt8(ascii: "b"): out.append(0x08); p += 1
                    case UInt8(ascii: "f"): out.append(0x0C); p += 1
                    case UInt8(ascii: "v"): out.append(0x0B); p += 1
                    case UInt8(ascii: "0"): out.append(0); p += 1
                    case UInt8(ascii: "x"):
                        guard p + 2 < b.count,
                              let v = UInt8(ConfigSource.string(b, p + 1, p + 3), radix: 16) else { throw ParseError() }
                        out.append(contentsOf: Array(String(UnicodeScalar(v)).utf8))
                        p += 3
                    case UInt8(ascii: "u"):
                        var unit = try hex4(at: p + 1)
                        p += 5
                        if unit >= 0xD800, unit < 0xDC00,
                           p + 1 < b.count, b[p] == UInt8(ascii: "\\"), b[p + 1] == UInt8(ascii: "u") {
                            let low = try hex4(at: p + 2)
                            if low >= 0xDC00, low < 0xE000 {
                                unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                                p += 6
                            }
                        }
                        guard let scalar = Unicode.Scalar(unit) else { throw ParseError() }
                        out.append(contentsOf: Array(String(Character(scalar)).utf8))
                    case 0x0A: p += 1                                    // line continuation
                    case 0x0D:
                        p += 1
                        if p < b.count, b[p] == 0x0A { p += 1 }
                    default: out.append(e); p += 1
                    }
                    continue
                }
                out.append(c)
                p += 1
            }
            throw ParseError()
        }

        func hex4(at q: Int) throws -> UInt32 {
            guard q + 4 <= b.count, let v = UInt32(ConfigSource.string(b, q, q + 4), radix: 16) else {
                throw ParseError()
            }
            return v
        }
    }

    // MARK: - Encoding

    private static func encodeJSON(
        _ value: ConfigValue, key: String, singleQuoted: Bool
    ) throws -> String {
        switch value {
        case .string(let s):
            let quote: Character = singleQuoted ? "'" : "\""
            var out = String(quote)
            for u in s.unicodeScalars {
                switch u {
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default:
                    if Character(u) == quote {
                        out += "\\\(quote)"
                    } else if u.value < 0x20 || u.value == 0x7F {
                        out += String(format: "\\u%04X", u.value)
                    } else {
                        out.unicodeScalars.append(u)
                    }
                }
            }
            out.append(quote)
            return out
        case .bool(let b): return b ? "true" : "false"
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
}
