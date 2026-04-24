import Foundation

/// Parser + serializer for `.json` and `.json5` files. JSON is handled
/// via `JSONSerialization`; JSON5 adds support for `//` + `/* */`
/// comments and trailing commas by stripping them before decode and
/// keeping the comment text in a sidecar map for round-trip.
///
/// Mod configs frequently use JSON5 for its comment friendliness
/// (Sodium, IrisShaders, etc.). Bare JSON round-trips cleanly too —
/// we just never have comments to restore.
public enum JSONParser {

    public static func parse(path: String, text: String, format: ConfigFormat) -> ConfigFile {
        // JSON5 preprocessing: strip comments + trailing commas.
        let (stripped, warnings) = (format == .json5)
            ? stripJSON5Features(text)
            : (text, [])

        guard let data = stripped.data(using: .utf8) else {
            return ConfigFile(
                path: path,
                format: .unknown,
                entries: [],
                rawText: text,
                parseWarnings: ["Could not encode as UTF-8"]
            )
        }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(
                with: data,
                options: [.fragmentsAllowed]
            )
        } catch {
            return ConfigFile(
                path: path,
                format: .unknown,
                entries: [],
                rawText: text,
                parseWarnings: ["Moor couldn't parse this JSON file. Showing it as raw text."]
            )
        }
        let entries = flatten(value: root, keyPath: [])
        return ConfigFile(
            path: path,
            format: format,
            entries: entries,
            rawText: text,
            parseWarnings: warnings
        )
    }

    /// Serializes the parsed file + edits back to a string. For JSON
    /// we re-emit using `JSONSerialization` with `.prettyPrinted` +
    /// `.sortedKeys` for stable ordering. JSON5 retains its original
    /// comments by doing a targeted per-line rewrite — we locate each
    /// changed key's line and swap the value token in place.
    public static func serialize(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) -> String {
        guard !updatedValues.isEmpty else { return original.rawText }

        if original.format == .json5 {
            // Per-line rewrite preserves comments + user formatting.
            return rewriteJSON5Lines(original: original, updatedValues: updatedValues)
        }

        // Plain JSON: re-decode, merge edits, re-encode.
        guard let data = original.rawText.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return original.rawText }

        for (displayKey, value) in updatedValues {
            let keyPath = displayKey.split(separator: ".").map(String.init)
            root = setValue(in: root, keyPath: keyPath, value: value)
        }
        guard let out = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ),
              let string = String(data: out, encoding: .utf8) else {
            return original.rawText
        }
        // JSONSerialization uses tabs + smart-escapes forward slashes;
        // normalize to 2-space indent + unescape `\/` for readability.
        return string
            .replacingOccurrences(of: "\\/", with: "/")
            + (original.rawText.hasSuffix("\n") ? "\n" : "")
    }

    // MARK: - Flatten

    /// Walks a JSONSerialization-produced tree + produces ordered
    /// `ConfigEntry` records. Scalars become leaves; nested objects
    /// contribute entries via dotted key paths.
    private static func flatten(value: Any, keyPath: [String]) -> [ConfigEntry] {
        if let dict = value as? [String: Any] {
            var out: [ConfigEntry] = []
            // Sorted for stability; round-trip re-emit also sorts.
            for key in dict.keys.sorted() {
                let childPath = keyPath + [key]
                out.append(contentsOf: flatten(value: dict[key]!, keyPath: childPath))
            }
            return out
        }
        if let arr = value as? [Any] {
            // Arrays of scalars become a single leaf entry carrying
            // the whole array. Arrays of objects lose their structure —
            // users who need to edit them drop into raw-text mode.
            let converted = arr.compactMap(scalar(from:))
            if converted.count == arr.count {
                return [ConfigEntry(keyPath: keyPath, value: .array(converted))]
            }
            return []
        }
        if let scalarValue = scalar(from: value) {
            return [ConfigEntry(keyPath: keyPath, value: scalarValue)]
        }
        return []
    }

    private static func scalar(from value: Any) -> ConfigValue? {
        if value is NSNull { return .null }
        // Foundation aliases Bool to char-backed NSNumber, which makes
        // the straightforward `as? Bool` / `objCType == "c"` checks
        // catch integer `1`/`0` as booleans. Use the CFBoolean singleton
        // identity to distinguish — `JSONSerialization` uses those for
        // true JSON booleans and plain NSNumber for integers.
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let type = String(cString: num.objCType)
            if type == "q" || type == "l" || type == "i" || type == "s" || type == "c" {
                return .int(num.int64Value)
            }
            return .double(num.doubleValue)
        }
        if let s = value as? String { return .string(s) }
        if let d = value as? Double { return .double(d) }
        if let n = value as? Int { return .int(Int64(n)) }
        return nil
    }

    // MARK: - Set into JSON tree

    private static func setValue(in root: Any, keyPath: [String], value: ConfigValue) -> Any {
        guard let head = keyPath.first else { return root }
        if keyPath.count == 1 {
            var dict = (root as? [String: Any]) ?? [:]
            dict[head] = value.asJSONObject()
            return dict
        }
        var dict = (root as? [String: Any]) ?? [:]
        let child = dict[head] ?? [String: Any]()
        dict[head] = setValue(in: child, keyPath: Array(keyPath.dropFirst()), value: value)
        return dict
    }

    // MARK: - JSON5 preprocessing

    /// Strips `//` line comments, `/* … */` block comments, and trailing
    /// commas before `]` / `}`. Returns the cleaned text + any warnings
    /// generated for unterminated comments.
    private static func stripJSON5Features(_ text: String) -> (String, [String]) {
        var out = ""
        out.reserveCapacity(text.count)
        var warnings: [String] = []
        var i = text.startIndex
        var inString = false
        var stringQuote: Character = "\""
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if ch == "\\", text.index(after: i) < text.endIndex {
                    out.append(ch)
                    out.append(text[text.index(after: i)])
                    i = text.index(i, offsetBy: 2)
                    continue
                }
                if ch == stringQuote { inString = false }
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                stringQuote = ch
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if ch == "/", text.index(after: i) < text.endIndex {
                let next = text[text.index(after: i)]
                if next == "/" {
                    // Line comment — skip to next newline.
                    while i < text.endIndex, text[i] != "\n" {
                        i = text.index(after: i)
                    }
                    continue
                }
                if next == "*" {
                    var j = text.index(i, offsetBy: 2)
                    var terminated = false
                    while j < text.endIndex {
                        if text[j] == "*", text.index(after: j) < text.endIndex,
                           text[text.index(after: j)] == "/" {
                            j = text.index(j, offsetBy: 2)
                            terminated = true
                            break
                        }
                        j = text.index(after: j)
                    }
                    if !terminated {
                        warnings.append("Unterminated /* */ comment")
                    }
                    i = j
                    continue
                }
            }
            out.append(ch)
            i = text.index(after: i)
        }
        // Strip trailing commas before `]` or `}`.
        let trailingCommaStripped = stripTrailingCommas(out)
        return (trailingCommaStripped, warnings)
    }

    private static func stripTrailingCommas(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var inString = false
        var stringQuote: Character = "\""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inString {
                if ch == "\\", i + 1 < chars.count {
                    out.append(ch)
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
                if ch == stringQuote { inString = false }
                out.append(ch)
                i += 1
                continue
            }
            if ch == "\"" || ch == "'" {
                inString = true
                stringQuote = ch
                out.append(ch)
                i += 1
                continue
            }
            if ch == "," {
                // Peek ahead past whitespace for closing bracket/brace.
                var j = i + 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, chars[j] == "]" || chars[j] == "}" {
                    // Skip the comma.
                    i += 1
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    // MARK: - JSON5 line rewriter

    /// Preserves comments + formatting by rewriting only the specific
    /// lines that hold edited keys. Matches top-level `"key":` tokens
    /// at the line level — good enough for the common JSON5 mod config
    /// shape (flat object with scalar values). Nested edits fall back
    /// to the plain-JSON re-encode path.
    private static func rewriteJSON5Lines(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) -> String {
        // Only attempt the in-place rewrite for flat key paths; nested
        // JSON5 edits punt to the plain-JSON path (which loses comments
        // but is correct).
        let hasNested = updatedValues.keys.contains { $0.contains(".") }
        if hasNested {
            // Fall through to the plain-JSON serializer. Comment loss is
            // the price of correctness on nested-key edits; common case
            // (sodium-options, EntityCulling) is flat.
            var pretend = original
            pretend = ConfigFile(
                path: original.path,
                format: .json,
                entries: original.entries,
                rawText: original.rawText
            )
            return serialize(original: pretend, updatedValues: updatedValues)
        }

        var lines = original.rawText.components(separatedBy: "\n")
        var remaining = updatedValues
        for idx in lines.indices {
            var line = lines[idx]
            for (key, newValue) in remaining {
                let needle = "\"\(key)\""
                guard let keyRange = line.range(of: needle) else { continue }
                guard let colonIdx = line.range(of: ":", range: keyRange.upperBound..<line.endIndex) else { continue }
                // Find end of the value (stop at comma, closing brace,
                // or trailing `//` comment — whichever comes first on
                // this line).
                let searchStart = colonIdx.upperBound
                let valueStart = skipWhitespace(line, from: searchStart)
                let valueEnd = findValueEnd(line, from: valueStart)
                let prefix = String(line[line.startIndex..<valueStart])
                let suffix = String(line[valueEnd..<line.endIndex])
                line = prefix + encodeJSON(newValue) + suffix
                remaining.removeValue(forKey: key)
            }
            lines[idx] = line
        }
        var out = lines.joined(separator: "\n")
        // Keys not found in the source: append before the final `}` if
        // present; otherwise drop (unknown key added to a non-object
        // root).
        if !remaining.isEmpty, let closeBrace = out.range(of: "}", options: .backwards) {
            let insertion = remaining.keys.sorted().map {
                "  \"\($0)\": \(encodeJSON(remaining[$0]!))"
            }.joined(separator: ",\n") + "\n"
            // Look backwards for the last non-whitespace character before `}`.
            let before = out[out.startIndex..<closeBrace.lowerBound]
            let after = out[closeBrace.lowerBound...]
            let trimmedBefore = before.trimmingCharacters(in: .whitespacesAndNewlines)
            let separator = trimmedBefore.hasSuffix(",") || trimmedBefore.hasSuffix("{") ? "" : ","
            out = trimmedBefore + separator + "\n" + insertion + after
        }
        return out
    }

    private static func skipWhitespace(_ s: String, from: String.Index) -> String.Index {
        var idx = from
        while idx < s.endIndex, s[idx].isWhitespace { idx = s.index(after: idx) }
        return idx
    }

    private static func findValueEnd(_ s: String, from start: String.Index) -> String.Index {
        var idx = start
        var inString = false
        var depth = 0
        while idx < s.endIndex {
            let ch = s[idx]
            if inString {
                if ch == "\\", s.index(after: idx) < s.endIndex {
                    idx = s.index(idx, offsetBy: 2)
                    continue
                }
                if ch == "\"" { inString = false }
                idx = s.index(after: idx)
                continue
            }
            if ch == "\"" { inString = true; idx = s.index(after: idx); continue }
            if ch == "[" || ch == "{" { depth += 1; idx = s.index(after: idx); continue }
            if ch == "]" || ch == "}" {
                if depth == 0 { return idx }
                depth -= 1
                idx = s.index(after: idx)
                continue
            }
            if depth == 0 && (ch == "," || ch == "\n") { return idx }
            // `//` line comment on this line terminates the value.
            if depth == 0, ch == "/", s.index(after: idx) < s.endIndex,
               s[s.index(after: idx)] == "/" {
                // Back up over any preceding whitespace so the comment
                // stays in place.
                var back = idx
                while back > start, s[s.index(before: back)].isWhitespace {
                    back = s.index(before: back)
                }
                return back
            }
            idx = s.index(after: idx)
        }
        return idx
    }

    private static func encodeJSON(_ value: ConfigValue) -> String {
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
        case .null: return "null"
        case .array(let items):
            return "[" + items.map(encodeJSON).joined(separator: ", ") + "]"
        case .table(let entries):
            let inner = entries.map { "\"\($0.0)\": \(encodeJSON($0.1))" }.joined(separator: ", ")
            return "{" + inner + "}"
        }
    }
}

private extension ConfigValue {
    /// Converts to a JSONSerialization-compatible object graph.
    func asJSONObject() -> Any {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b
        case .int(let n): return NSNumber(value: n)
        case .double(let d): return NSNumber(value: d)
        case .null: return NSNull()
        case .array(let items):
            return items.map { $0.asJSONObject() }
        case .table(let entries):
            var dict: [String: Any] = [:]
            for (k, v) in entries { dict[k] = v.asJSONObject() }
            return dict
        }
    }
}
