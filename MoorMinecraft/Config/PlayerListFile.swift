import Foundation

/// Parsed representation of one of Minecraft's user-list JSON files.
/// Holds the entries as dictionaries rather than strongly-typed per-
/// format structs so we preserve any fields the server wrote that we
/// don't explicitly know about (forward compatibility when Mojang adds
/// new keys).
///
/// Serialization emits pretty-printed JSON that matches what vanilla
/// produces — 2-space indent, keys in insertion order where possible.
public struct PlayerListFile: Sendable, Equatable {
    public var format: PlayerListFormat
    public var entries: [Entry]

    /// One row in the list. `raw` is the full decoded dictionary from
    /// the source file; typed accessors read known fields from it.
    public struct Entry: Sendable, Equatable, Hashable, Identifiable {
        public let id: UUID
        public var raw: [String: JSONValue]

        public init(id: UUID = UUID(), raw: [String: JSONValue]) {
            self.id = id
            self.raw = raw
        }

        public var name: String? {
            if case .string(let s) = raw["name"] { return s }
            return nil
        }
        public var uuid: String? {
            if case .string(let s) = raw["uuid"] { return s }
            return nil
        }
        public var ip: String? {
            if case .string(let s) = raw["ip"] { return s }
            return nil
        }
        public var level: Int? {
            if case .int(let n) = raw["level"] { return Int(n) }
            return nil
        }
        public var bypassesPlayerLimit: Bool? {
            if case .bool(let b) = raw["bypassesPlayerLimit"] { return b }
            return nil
        }
        public var reason: String? {
            if case .string(let s) = raw["reason"] { return s }
            return nil
        }
        public var expires: String? {
            if case .string(let s) = raw["expires"] { return s }
            return nil
        }
        public var created: String? {
            if case .string(let s) = raw["created"] { return s }
            return nil
        }
    }

    /// Scoped JSON value alias. We avoid pulling in `ConfigValue` here
    /// because this file has no need for `.array` / `.table` at the
    /// entry level — player-list entries are flat dicts of scalars.
    public enum JSONValue: Sendable, Equatable, Hashable {
        case string(String)
        case bool(Bool)
        case int(Int64)
        case double(Double)
        case null
    }

    // MARK: - Parse

    public static func parse(format: PlayerListFormat, text: String) throws -> PlayerListFile {
        guard let data = text.data(using: .utf8) else {
            throw PlayerListError.invalidEncoding
        }
        // Empty file → empty list. Vanilla writes "[]" on a fresh
        // install but we tolerate completely empty bytes too.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return PlayerListFile(format: format, entries: [])
        }
        let root = try JSONSerialization.jsonObject(with: data, options: [])
        guard let array = root as? [Any] else {
            throw PlayerListError.notAnArray
        }
        var entries: [Entry] = []
        for item in array {
            guard let dict = item as? [String: Any] else {
                throw PlayerListError.entryNotAnObject
            }
            var raw: [String: JSONValue] = [:]
            for (key, value) in dict {
                if let v = toJSONValue(value) { raw[key] = v }
            }
            entries.append(Entry(raw: raw))
        }
        return PlayerListFile(format: format, entries: entries)
    }

    private static func toJSONValue(_ value: Any) -> JSONValue? {
        if value is NSNull { return .null }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return .bool(num.boolValue) }
            let type = String(cString: num.objCType)
            if type == "q" || type == "l" || type == "i" || type == "s" || type == "c" {
                return .int(num.int64Value)
            }
            return .double(num.doubleValue)
        }
        if let s = value as? String { return .string(s) }
        return nil
    }

    // MARK: - Serialize

    /// Emits pretty-printed JSON. Matches vanilla's 2-space indent.
    /// Returns bytes suitable for writing back over SFTP.
    public func serialize() -> String {
        // Empty array: vanilla writes exactly `[]`. JSONSerialization
        // pretty-prints this as `[\n\n]` which is valid but uncanonical
        // so special-case it.
        if entries.isEmpty { return "[]\n" }

        let array: [Any] = entries.map { entry -> [String: Any] in
            var dict: [String: Any] = [:]
            for (key, value) in entry.raw {
                dict[key] = Self.fromJSONValue(value)
            }
            return dict
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: array,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return "[]\n"
        }
        // `.sortedKeys` alphabetizes per-entry keys — stable diff,
        // matches vanilla's canonical order. Normalize tabs → 2 spaces
        // for readability.
        var out = String(data: data, encoding: .utf8) ?? "[]"
        out = out.replacingOccurrences(of: "\\/", with: "/")
        // JSONSerialization .prettyPrinted uses 2-space indent; no
        // normalization needed.
        if !out.hasSuffix("\n") { out += "\n" }
        return out
    }

    private static func fromJSONValue(_ value: JSONValue) -> Any {
        switch value {
        case .string(let s): return s
        case .bool(let b): return b
        case .int(let n): return NSNumber(value: n)
        case .double(let d): return NSNumber(value: d)
        case .null: return NSNull()
        }
    }

    // MARK: - Mutations

    public mutating func append(_ entry: Entry) {
        entries.append(entry)
    }

    public mutating func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func updateEntry(id: UUID, transform: (inout Entry) -> Void) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        transform(&entries[idx])
    }
}

public enum PlayerListError: Error, Equatable {
    case invalidEncoding
    case notAnArray
    case entryNotAnObject
}
