import Foundation

/// Pulls the Minecraft version (and loader version when available) out of the
/// server jar filenames we see at the detected root. Only runs for engines
/// whose jar naming is constrained + documented — we never guess at version
/// numbers from arbitrary filenames, because mod jars often have numeric
/// segments that aren't the MC version and getting that wrong silently is
/// worse than not reporting at all.
///
/// Patterns (case-insensitive, anchored):
///
///   Forge:      forge-<mc>-<loader>.jar
///   NeoForge:   neoforge-<mc>-<loader>.jar
///   Paper:      paper-<mc>-<build>.jar    or  paper-<mc>.jar
///   Spigot:     spigot-<mc>.jar
///   Vanilla:    minecraft_server.<mc>.jar or  minecraft_server-<mc>.jar
///   Fabric:     fabric-server-launch.jar  (no version in filename — nil, nil)
///
/// `<mc>` is strictly `\d+\.\d+(\.\d+)?` — no snapshot names, no build tags.
public enum ServerVersionExtractor {
    public struct Result: Sendable, Equatable {
        public let minecraftVersion: String?
        public let loaderVersion: String?

        public init(minecraftVersion: String? = nil, loaderVersion: String? = nil) {
            self.minecraftVersion = minecraftVersion
            self.loaderVersion = loaderVersion
        }
    }

    /// Extracts versions for the given engine from root-level filenames.
    /// Passing the engine explicitly lets us skip patterns that can't match
    /// (e.g. don't scan for forge-*.jar on a Fabric server).
    public static func extract(
        engine: MinecraftDetection.Engine?,
        filenames: [String]
    ) -> Result {
        let lowered = filenames.map { $0.lowercased() }
        switch engine {
        case .forge:
            if let r = firstMatch(of: Patterns.forgePattern, in: lowered, loaderGroup: true) {
                return r
            }
        case .neoforge:
            if let r = firstMatch(of: Patterns.neoforgePattern, in: lowered, loaderGroup: true) {
                return r
            }
        case .paper:
            if let r = firstMatch(of: Patterns.paperPattern, in: lowered, loaderGroup: false) {
                return r
            }
        case .spigot:
            if let r = firstMatch(of: Patterns.spigotPattern, in: lowered, loaderGroup: false) {
                return r
            }
        case .vanilla:
            if let r = firstMatch(of: Patterns.vanillaPattern, in: lowered, loaderGroup: false) {
                return r
            }
        case .fabric, .none:
            break
        }
        return Result()
    }

    private static func firstMatch(of regex: NSRegularExpression, in names: [String], loaderGroup: Bool) -> Result? {
        for name in names {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let match = regex.firstMatch(in: name, options: [], range: range) else { continue }
            guard let mcRange = Range(match.range(at: 1), in: name) else { continue }
            let mc = String(name[mcRange])
            var loader: String? = nil
            if loaderGroup, match.numberOfRanges >= 3, let loaderRange = Range(match.range(at: 2), in: name) {
                loader = String(name[loaderRange])
            }
            return Result(minecraftVersion: mc, loaderVersion: loader)
        }
        return nil
    }

    private enum Patterns {
        static let mcVersion = #"(\d+\.\d+(?:\.\d+)?)"#
        static let loaderVersion = #"([\w.-]+)"#

        static let forgePattern = try! NSRegularExpression(
            pattern: "^forge-\(mcVersion)-\(loaderVersion)\\.jar$"
        )
        static let neoforgePattern = try! NSRegularExpression(
            pattern: "^neoforge-\(mcVersion)-\(loaderVersion)\\.jar$"
        )
        static let paperPattern = try! NSRegularExpression(
            // paper-1.20.1-196.jar OR paper-1.20.1.jar
            pattern: "^paper-\(mcVersion)(?:-[\\w.-]+)?\\.jar$"
        )
        static let spigotPattern = try! NSRegularExpression(
            pattern: "^spigot-?\(mcVersion)\\.jar$"
        )
        static let vanillaPattern = try! NSRegularExpression(
            // minecraft_server.1.20.1.jar  OR  minecraft_server-1.20.1.jar
            pattern: "^minecraft_server[.\\-]\(mcVersion)\\.jar$"
        )
    }
}
