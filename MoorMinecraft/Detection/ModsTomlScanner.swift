import Foundation

/// Hand-rolled minimal scanner for Forge / NeoForge `mods.toml`. Deliberately
/// NOT a full TOML parser — we only need three pieces of information:
/// - the list of `modId` values (each declared inside a `[[mods]]` table)
/// - the `side` value if present (inside the same table or at top level)
/// - the `displayTest` value if present (less common but sometimes used as
///   a signal)
///
/// TOML features we intentionally don't handle: inline tables, multi-line
/// strings, arrays that aren't one-line, literal strings with special
/// quoting, escape sequences inside strings. If the file uses any of those
/// in one of the fields we care about, the scanner returns nil for that
/// field (detector falls through to the next strategy).
///
/// Adopt TOMLKit if we ever hit a `mods.toml` we can't parse.
struct ModsTomlScanner: Sendable {
    struct Result: Sendable, Hashable {
        var modIds: [String]
        var side: String?
        var displayTest: String?
    }

    /// Parses the UTF-8 contents of a mods.toml / neoforge.mods.toml file.
    static func scan(_ contents: String) -> Result {
        var modIds: [String] = []
        var topLevelSide: String?
        var topLevelDisplayTest: String?
        var perModSide: String?
        var perModDisplayTest: String?
        var inModsTable = false

        for rawLine in contents.components(separatedBy: .newlines) {
            // Strip trailing `# comment`.
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("[[") && line.hasSuffix("]]") {
                let name = line.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
                inModsTable = (name == "mods")
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                // Any single-bracket table header leaves the mods table
                // (we're only looking at top-level + [[mods]] entries).
                inModsTable = false
                continue
            }

            guard let (key, value) = parseKeyValue(line) else { continue }

            if inModsTable {
                switch key {
                case "modId":   modIds.append(value)
                case "side" where perModSide == nil: perModSide = value
                case "displayTest" where perModDisplayTest == nil: perModDisplayTest = value
                default: break
                }
            } else {
                switch key {
                case "side" where topLevelSide == nil: topLevelSide = value
                case "displayTest" where topLevelDisplayTest == nil: topLevelDisplayTest = value
                default: break
                }
            }
        }

        return Result(
            modIds: modIds,
            side: perModSide ?? topLevelSide,
            displayTest: perModDisplayTest ?? topLevelDisplayTest
        )
    }

    // MARK: - Tiny line parsers

    private static func stripComment(_ line: String) -> String {
        // Drop everything from the first unescaped # that isn't inside a
        // quoted value. Cheap heuristic: look for # that isn't inside
        // double-quotes on the same line.
        var inQuotes = false
        var result = ""
        for ch in line {
            if ch == "\"" { inQuotes.toggle() }
            if ch == "#" && !inQuotes { break }
            result.append(ch)
        }
        return result
    }

    private static func parseKeyValue(_ line: String) -> (key: String, value: String)? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces)
        var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        // Strip surrounding quotes from string values. Leave numbers /
        // booleans as-is.
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        } else if value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        guard !key.isEmpty, !value.isEmpty else { return nil }
        return (key, value)
    }
}
