import Foundation

/// Why an edit could not be applied. Thrown by every parser's
/// `serialize` and by `ConfigEditor.apply`; the save path surfaces the
/// message to the user instead of reporting a save that didn't happen.
public enum ConfigEditError: Error, Equatable, LocalizedError {
    case keyNotFound(String)
    case notEditable(key: String, reason: String)
    case unsupportedValue(key: String, reason: String)
    case wrongFormat(ConfigFormat)
    case verificationFailed(String)
    case sourceUnreadable(String)

    public var errorDescription: String? {
        switch self {
        case .keyNotFound(let key):
            return "The setting \"\(key)\" no longer exists in the file on the server, so it wasn't saved."
        case .notEditable(let key, let reason):
            return "\"\(key)\" can't be edited here: \(reason)"
        case .unsupportedValue(let key, let reason):
            return "The new value for \"\(key)\" can't be written: \(reason)"
        case .wrongFormat(let format):
            return "This file isn't in a format Moor can edit structurally (\(format.rawValue))."
        case .verificationFailed(let detail):
            return "Moor couldn't confirm the edit would round-trip safely, so nothing was written. \(detail)"
        case .sourceUnreadable(let detail):
            return detail
        }
    }
}

/// One physical line of a source file, addressed by UTF-8 byte offsets.
struct SourceLine {
    /// Offset of the first content byte.
    let start: Int
    /// Offset one past the last content byte (excludes `\n` and a
    /// preceding `\r`).
    let end: Int
    let text: String
}

enum ConfigSource {
    /// Splits on `\n`, treating a preceding `\r` as part of the
    /// terminator so CRLF files parse the same as LF files. A final
    /// empty segment (text ending in a newline) is not emitted.
    static func lines(of bytes: [UInt8]) -> [SourceLine] {
        var out: [SourceLine] = []
        var start = 0
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A {
                var end = i
                if end > start, bytes[end - 1] == 0x0D { end -= 1 }
                out.append(SourceLine(start: start, end: end, text: string(bytes, start, end)))
                start = i + 1
            }
            i += 1
        }
        if start < bytes.count {
            var end = bytes.count
            if end > start, bytes[end - 1] == 0x0D { end -= 1 }
            out.append(SourceLine(start: start, end: end, text: string(bytes, start, end)))
        }
        return out
    }

    static func string(_ bytes: [UInt8], _ from: Int, _ to: Int) -> String {
        guard from <= to, from >= 0, to <= bytes.count else { return "" }
        return String(decoding: bytes[from..<to], as: UTF8.self)
    }

    static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 }

    /// Index of the line containing byte offset `offset` (clamped).
    static func lineIndex(containing offset: Int, in lines: [SourceLine]) -> Int {
        var lo = 0
        var hi = lines.count - 1
        var result = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].start <= offset {
                result = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return result
    }

    /// Replaces the given disjoint byte ranges and returns the new text.
    static func apply(
        _ replacements: [(range: Range<Int>, text: String)],
        to bytes: [UInt8]
    ) throws -> String {
        let sorted = replacements.sorted { $0.range.lowerBound > $1.range.lowerBound }
        var out = bytes
        var previousLower = Int.max
        for rep in sorted {
            guard rep.range.upperBound <= previousLower,
                  rep.range.upperBound <= out.count else {
                throw ConfigEditError.verificationFailed("Edit ranges overlap.")
            }
            out.replaceSubrange(rep.range, with: Array(rep.text.utf8))
            previousLower = rep.range.lowerBound
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Flags every entry whose display key occurs more than once: an
    /// edit keyed by `displayKey` could not say which one it means.
    static func flagDuplicates(_ entries: [ConfigEntry]) -> [ConfigEntry] {
        var counts: [String: Int] = [:]
        for e in entries { counts[e.displayKey, default: 0] += 1 }
        return entries.map { e in
            (counts[e.displayKey] ?? 0) > 1 && e.isEditable
                ? e.markedReadOnly("This key appears more than once in the file.")
                : e
        }
    }

    /// Looks up every requested edit and checks it can be applied.
    /// Throws for unknown keys, read-only entries, and values whose type
    /// can't be reconciled with the original.
    static func resolve(
        original: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> [(entry: ConfigEntry, range: Range<Int>, value: ConfigValue)] {
        var out: [(entry: ConfigEntry, range: Range<Int>, value: ConfigValue)] = []
        for key in updatedValues.keys.sorted() {
            guard let newValue = updatedValues[key] else { continue }
            guard let entry = original.entries.first(where: { $0.displayKey == key }) else {
                throw ConfigEditError.keyNotFound(key)
            }
            guard entry.isEditable, let range = entry.valueByteRange else {
                throw ConfigEditError.notEditable(
                    key: key,
                    reason: entry.readOnlyReason ?? "It isn't a plain value."
                )
            }
            guard range.upperBound <= original.rawText.utf8.count else {
                throw ConfigEditError.verificationFailed("Stale parse of \"\(key)\".")
            }
            out.append((entry, range, try coerce(newValue, toMatch: entry.value, key: key)))
        }
        return out
    }

    /// Keeps the file's value type stable. A UI editor may hand back a
    /// string for an int field (enum pickers do); convert when the text
    /// is valid for the original type, refuse otherwise.
    static func coerce(_ new: ConfigValue, toMatch original: ConfigValue, key: String) throws -> ConfigValue {
        switch new {
        case .array, .table, .null:
            throw ConfigEditError.unsupportedValue(key: key, reason: "only single values can be written.")
        default: break
        }
        switch (original, new) {
        case (.string, .string), (.bool, .bool), (.int, .int), (.double, .double), (.double, .int):
            return new
        case (.string, _):
            return .string(new.displayString)
        case (.bool, .string(let s)):
            switch s.lowercased() {
            case "true": return .bool(true)
            case "false": return .bool(false)
            default: throw ConfigEditError.unsupportedValue(key: key, reason: "\"\(s)\" isn't true or false.")
            }
        case (.int, .string(let s)):
            guard let n = Int64(s.trimmingCharacters(in: .whitespaces)) else {
                throw ConfigEditError.unsupportedValue(key: key, reason: "\"\(s)\" isn't a whole number.")
            }
            return .int(n)
        case (.double, .string(let s)):
            guard let d = Double(s.trimmingCharacters(in: .whitespaces)) else {
                throw ConfigEditError.unsupportedValue(key: key, reason: "\"\(s)\" isn't a number.")
            }
            return .double(d)
        case (.int, .double(let d)):
            guard d.rounded() == d, abs(d) < 9e15 else {
                throw ConfigEditError.unsupportedValue(key: key, reason: "\(d) isn't a whole number.")
            }
            return .int(Int64(d))
        default:
            throw ConfigEditError.unsupportedValue(key: key, reason: "its type doesn't match the existing value.")
        }
    }

    /// `true` when `a` and `b` mean the same thing for verification.
    static func lenientEqual(_ a: ConfigValue, _ b: ConfigValue) -> Bool {
        if a == b { return true }
        return a.displayString.lowercased() == b.displayString.lowercased()
    }
}

/// Single entry point the app uses to parse and edit config files.
/// `apply` re-parses its own output and refuses to return text whose
/// structure or untouched values changed.
public enum ConfigEditor {
    public static func parse(path: String, text: String, format: ConfigFormat) -> ConfigFile {
        switch format {
        case .javaProperties: return JavaPropertiesParser.parse(path: path, text: text)
        case .toml: return TOMLParser.parse(path: path, text: text)
        case .yaml: return YAMLParser.parse(path: path, text: text)
        case .json, .json5: return JSONParser.parse(path: path, text: text, format: format)
        case .unknown: return ConfigFile(path: path, format: .unknown, entries: [], rawText: text)
        }
    }

    public static func apply(
        file: ConfigFile,
        updatedValues: [String: ConfigValue]
    ) throws -> String {
        guard !updatedValues.isEmpty else { return file.rawText }
        let out: String
        switch file.format {
        case .javaProperties: out = try JavaPropertiesParser.serialize(original: file, updatedValues: updatedValues)
        case .toml: out = try TOMLParser.serialize(original: file, updatedValues: updatedValues)
        case .yaml: out = try YAMLParser.serialize(original: file, updatedValues: updatedValues)
        case .json, .json5: out = try JSONParser.serialize(original: file, updatedValues: updatedValues)
        case .unknown: throw ConfigEditError.wrongFormat(.unknown)
        }
        try verify(original: file, output: out, updatedValues: updatedValues)
        return out
    }

    private static func verify(
        original: ConfigFile,
        output: String,
        updatedValues: [String: ConfigValue]
    ) throws {
        let reparsed = parse(path: original.path, text: output, format: original.format)
        guard reparsed.format == original.format else {
            throw ConfigEditError.verificationFailed("The edited file no longer parses.")
        }
        guard reparsed.entries.count == original.entries.count else {
            throw ConfigEditError.verificationFailed("The edited file has a different set of keys.")
        }
        for (before, after) in zip(original.entries, reparsed.entries) {
            guard before.keyPath == after.keyPath else {
                throw ConfigEditError.verificationFailed("Key \"\(before.displayKey)\" moved.")
            }
            if let edit = updatedValues[before.displayKey] {
                guard ConfigSource.lenientEqual(edit, after.value) else {
                    throw ConfigEditError.verificationFailed("Key \"\(before.displayKey)\" didn't take the new value.")
                }
            } else if before.value != after.value {
                throw ConfigEditError.verificationFailed("Key \"\(before.displayKey)\" changed unexpectedly.")
            }
        }
    }
}
