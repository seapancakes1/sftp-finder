import Foundation

/// Discriminator for the parser family used on a discovered config file.
/// `.unknown` is reserved for files whose format we recognize by extension
/// but whose contents contain constructs our hand-rolled parsers don't
/// handle (e.g. YAML anchors, TOML array-of-tables, JSON5 corner cases).
/// Files marked `.unknown` surface in the UI as raw-text editors so the
/// user never loses the ability to edit a file just because we can't
/// structure it.
public enum ConfigFormat: String, Sendable, Hashable, Codable {
    case javaProperties
    case yaml
    case toml
    case json
    case json5
    case unknown

    /// Maps a lowercased file extension (with or without the leading dot)
    /// plus well-known extensionless filenames to the corresponding
    /// format. `eula.txt` is special-cased as properties since that's
    /// what vanilla writes. Everything unmatched → `.unknown`.
    public static func forFilename(_ filename: String) -> ConfigFormat {
        let lower = filename.lowercased()
        if lower == "eula.txt" { return .javaProperties }
        guard let dot = lower.lastIndex(of: ".") else { return .unknown }
        let ext = String(lower[lower.index(after: dot)...])
        switch ext {
        case "properties":    return .javaProperties
        case "yml", "yaml":   return .yaml
        case "toml":          return .toml
        case "json":          return .json
        case "json5":         return .json5
        default:              return .unknown
        }
    }
}

/// Dynamic value carried by a `ConfigEntry`. Models the subset of types
/// all four format families share: scalars, homogeneous primitive arrays,
/// and nested string-keyed tables. Datetimes, binary blobs, and exotic
/// constructs don't appear here — files that need them fall through to
/// raw-text mode via `ConfigFormat.unknown`.
public enum ConfigValue: Sendable, Equatable, Hashable {
    case string(String)
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case array([ConfigValue])
    case table([(String, ConfigValue)])   // ordered pairs — preserves source order
    case null

    /// Convenience for the 90% case: fetch a scalar's string-ish rendering
    /// for display purposes. Arrays + tables render as their raw syntax.
    public var displayString: String {
        switch self {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .null: return ""
        case .array(let items):
            return "[" + items.map(\.displayString).joined(separator: ", ") + "]"
        case .table(let entries):
            return "{" + entries.map { "\($0.0): \($0.1.displayString)" }.joined(separator: ", ") + "}"
        }
    }

    public static func == (lhs: ConfigValue, rhs: ConfigValue) -> Bool {
        switch (lhs, rhs) {
        case (.string(let a), .string(let b)): return a == b
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.double(let a), .double(let b)): return a == b
        case (.null, .null): return true
        case (.array(let a), .array(let b)): return a == b
        case (.table(let a), .table(let b)):
            guard a.count == b.count else { return false }
            for (l, r) in zip(a, b) where l.0 != r.0 || l.1 != r.1 { return false }
            return true
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .string(let s): hasher.combine(0); hasher.combine(s)
        case .bool(let b): hasher.combine(1); hasher.combine(b)
        case .int(let n): hasher.combine(2); hasher.combine(n)
        case .double(let d): hasher.combine(3); hasher.combine(d)
        case .null: hasher.combine(4)
        case .array(let xs): hasher.combine(5); xs.forEach { hasher.combine($0) }
        case .table(let kvs):
            hasher.combine(6)
            for (k, v) in kvs { hasher.combine(k); hasher.combine(v) }
        }
    }
}

/// One key→value record in a parsed config file. For formats with nested
/// structure (YAML maps, TOML tables, JSON objects), nested scalars are
/// flattened into `keyPath` so a single `[ConfigEntry]` represents the
/// whole file in source order. The sheet UI renders them that way.
public struct ConfigEntry: Sendable, Equatable, Hashable {
    public let keyPath: [String]
    public let value: ConfigValue
    /// Source line range the entry occupied in the original file bytes.
    /// Used by serializers to preserve surrounding comments + blank
    /// lines when only some entries changed. `nil` for entries the
    /// parser couldn't locate in the source (synthesized adds).
    public let originalLineRange: Range<Int>?
    /// Inline comment on the same line (e.g. `pvp=true # friendly`).
    /// Preserved on round-trip.
    public let trailingComment: String?
    /// UTF-8 byte range of the value token inside `ConfigFile.rawText`.
    /// Serializers replace exactly these bytes (and nothing else) when
    /// the entry is edited. `nil` when the parser couldn't locate it.
    public let valueByteRange: Range<Int>?
    /// `false` when the entry can't be edited without risking
    /// corruption (inline lists/maps, block scalars, duplicate keys,
    /// ...). The UI must not offer an edit field for such entries and
    /// serializers throw if an edit for one is requested.
    public let isEditable: Bool
    /// Short human explanation shown instead of an editor when
    /// `isEditable` is `false`.
    public let readOnlyReason: String?

    public init(
        keyPath: [String],
        value: ConfigValue,
        originalLineRange: Range<Int>? = nil,
        trailingComment: String? = nil,
        valueByteRange: Range<Int>? = nil,
        isEditable: Bool = true,
        readOnlyReason: String? = nil
    ) {
        self.keyPath = keyPath
        self.value = value
        self.originalLineRange = originalLineRange
        self.trailingComment = trailingComment
        self.valueByteRange = valueByteRange
        self.isEditable = isEditable && valueByteRange != nil
        self.readOnlyReason = (isEditable && valueByteRange != nil)
            ? nil
            : (readOnlyReason ?? "This value can't be edited safely here.")
    }

    /// Copy of this entry flagged read-only.
    func markedReadOnly(_ reason: String) -> ConfigEntry {
        ConfigEntry(
            keyPath: keyPath,
            value: value,
            originalLineRange: originalLineRange,
            trailingComment: trailingComment,
            valueByteRange: valueByteRange,
            isEditable: false,
            readOnlyReason: reason
        )
    }

    /// Dot-joined key path, used as both display label and as the key
    /// of the sheet's pending-edits dictionary.
    public var displayKey: String { keyPath.joined(separator: ".") }
}

/// Parsed form of a discovered config file. Round-trip invariant:
/// - unchanged files serialize back byte-identical
/// - changed files differ only at the lines of edited entries (plus
///   any adjacent trailing-comment rows that follow the entry)
///
/// When `format == .unknown`, `entries` is empty and `rawText` is
/// authoritative. The UI renders a raw-text editor for such files.
public struct ConfigFile: Sendable {
    public let path: String
    public let format: ConfigFormat
    public let entries: [ConfigEntry]
    public let rawText: String
    public let parseWarnings: [String]

    public init(
        path: String,
        format: ConfigFormat,
        entries: [ConfigEntry],
        rawText: String,
        parseWarnings: [String] = []
    ) {
        self.path = path
        self.format = format
        self.entries = entries
        self.rawText = rawText
        self.parseWarnings = parseWarnings
    }

    /// Fast lookup from a dot-joined key back to the source entry. Built
    /// lazily since files with hundreds of keys don't pay for the dict
    /// unless the caller actually reaches for it.
    public func entry(forDisplayKey key: String) -> ConfigEntry? {
        entries.first { $0.displayKey == key }
    }
}
