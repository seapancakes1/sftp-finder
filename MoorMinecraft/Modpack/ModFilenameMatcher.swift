import Foundation

/// Heuristic parser for Minecraft mod jar filenames.
///
/// Recognizes the trailing `-<version>[...]` segment so two jars for the same
/// mod but different versions can be identified as "the same mod" for update
/// planning. Example:
///
/// ```
/// sodium-fabric-0.5.8.jar       → prefix "sodium-fabric", version "0.5.8"
/// sodium-fabric-0.5.9.jar       → prefix "sodium-fabric", version "0.5.9"
/// iris-1.7.0+mc1.20.1.jar       → prefix "iris",          version "1.7.0+mc1.20.1"
/// appleskin-fabric-mc1.20-3.0.0 → prefix "appleskin-fabric-mc1.20", version "3.0.0"
/// no-version-marker.jar         → prefix "no-version-marker", version ""
/// ```
///
/// Two jars are "the same mod" iff their prefixes match case-insensitively.
/// This is a best-effort match; M4's hash-based Modrinth lookup will
/// eventually replace it for mods published to Modrinth.
public struct ModFilename: Equatable, Hashable, Sendable {
    public let prefix: String
    public let version: String

    public init(prefix: String, version: String) {
        self.prefix = prefix
        self.version = version
    }
}

public enum ModFilenameMatcher {
    public static func parse(_ filename: String) -> ModFilename {
        let stripped = Self.stripJarExtension(filename)
        guard !stripped.isEmpty else { return ModFilename(prefix: "", version: "") }

        // Scan right-to-left for the last "-" that's immediately followed by a
        // decimal digit. Everything left of that hyphen is the prefix;
        // everything right is the version (which may include "+" / "." / etc.).
        var index = stripped.index(before: stripped.endIndex)
        while index > stripped.startIndex {
            if stripped[index] == "-" {
                let next = stripped.index(after: index)
                if next < stripped.endIndex, stripped[next].isASCIIDigit {
                    return ModFilename(
                        prefix: String(stripped[..<index]),
                        version: String(stripped[next...])
                    )
                }
            }
            index = stripped.index(before: index)
        }
        return ModFilename(prefix: stripped, version: "")
    }

    public static func areSameMod(_ a: String, _ b: String) -> Bool {
        parse(a).prefix.lowercased() == parse(b).prefix.lowercased()
    }

    private static func stripJarExtension(_ filename: String) -> String {
        if filename.lowercased().hasSuffix(".jar") {
            return String(filename.dropLast(4))
        }
        return filename
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        return scalar.value >= 0x30 && scalar.value <= 0x39
    }
}
