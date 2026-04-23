import Foundation
import MoorCore

/// Known-key metadata for standard Minecraft / Paper / Bukkit config
/// files. Powers the typed-editor + help-text rendering in the Config
/// Explorer's right pane. Mod configs aren't in the catalog; they fall
/// through to generic format-native rendering.
///
/// The catalog is bundled as JSON under `MoorMinecraft/Resources/` so
/// extending it (new keys, new files) is a pure-data change — no
/// recompile needed beyond embedding the updated resource.
public struct ConfigCatalog: Sendable {
    public enum ValueKind: String, Sendable, Codable {
        case bool
        case int
        case double
        case string
        case multiline
        case motd
        case enumeration
    }

    public struct Entry: Sendable, Codable, Hashable {
        /// Glob the catalog matches against the file's **basename** —
        /// e.g. `"server.properties"`, `"paper-global.yml"`.
        public let fileGlob: String
        public let key: String
        public let kind: ValueKind
        public let enumValues: [String]?
        public let defaultValue: String?
        public let help: String?
        public let restartRequired: Bool
        public let wikiURL: String?

        enum CodingKeys: String, CodingKey {
            case fileGlob
            case key
            case kind = "type"
            case enumValues
            case defaultValue = "default"
            case help
            case restartRequired
            case wikiURL
        }

        public var wikiLink: URL? { wikiURL.flatMap(URL.init(string:)) }
    }

    private struct Payload: Codable {
        let entries: [Entry]
    }

    public static let shared: ConfigCatalog = loadBundled()

    private let entries: [Entry]
    /// `(fileBasename, key) → Entry` index; built once at init so lookup
    /// is O(1) per call regardless of catalog size.
    private let index: [String: Entry]

    public init(entries: [Entry]) {
        self.entries = entries
        var built: [String: Entry] = [:]
        for entry in entries {
            built["\(entry.fileGlob)|\(entry.key)"] = entry
        }
        self.index = built
    }

    /// Looks up metadata for a key in a file. `filename` is matched
    /// against each entry's glob — current catalog uses exact basename
    /// matches only, so this is a straight string lookup.
    public func entry(forFilename filename: String, key: String) -> Entry? {
        let base = (filename as NSString).lastPathComponent
        if let hit = index["\(base)|\(key)"] { return hit }
        return nil
    }

    /// True when any changed key in `updatedKeys` has `restartRequired`
    /// in this catalog, OR the file is `server.properties` (always
    /// treated as restart-required — vanilla reloads its config only on
    /// restart and many keys have no runtime-reconfigurable path).
    public func requiresRestart(filename: String, updatedKeys: [String]) -> Bool {
        let base = (filename as NSString).lastPathComponent
        if base == "server.properties" { return true }
        return updatedKeys.contains { key in
            entry(forFilename: filename, key: key)?.restartRequired == true
        }
    }

    // MARK: - Bundled loader

    private final class _BundleToken {}

    private static func loadBundled() -> ConfigCatalog {
        let bundle = Bundle(for: _BundleToken.self)
        guard let url = bundle.url(forResource: "ConfigCatalog", withExtension: "json") else {
            MoorLog.minecraft.error("ConfigCatalog.json missing from bundle")
            return ConfigCatalog(entries: [])
        }
        do {
            let data = try Data(contentsOf: url)
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            return ConfigCatalog(entries: payload.entries)
        } catch {
            MoorLog.minecraft.error(
                "ConfigCatalog load failed: \(String(describing: error), privacy: .public)"
            )
            return ConfigCatalog(entries: [])
        }
    }
}
