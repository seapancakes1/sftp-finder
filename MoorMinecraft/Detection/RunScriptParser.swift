import Foundation

/// Parses a Minecraft server's `run.sh` / `run.bat` (or the equivalent
/// `user_jvm_args.txt` + launcher args) and extracts the engine + MC +
/// loader versions from the embedded launcher-libraries path.
///
/// Modern NeoForge (all versions) and Forge (1.17+) installs don't leave
/// a plain `neoforge-<ver>.jar` or `forge-<ver>.jar` at the server root —
/// they use a launcher pattern where `run.sh` contains something like:
///
/// ```
/// java @user_jvm_args.txt \
///     @libraries/net/neoforged/neoforge/21.1.95/unix_args.txt "$@"
/// ```
///
/// ...which carries both the engine identity and a version string. This
/// parser walks that line to produce `(engine, mcVersion, loaderVersion)`.
///
/// Filename-based detection via [`EngineClassifier`](EngineClassifier.swift)
/// handles older layouts; this parser only runs as a fallback when the
/// root listing has the "is Minecraft" signals but no matching jar.
public enum RunScriptParser {
    public struct Parsed: Equatable {
        public let engine: MinecraftDetection.Engine
        public let minecraftVersion: String?
        public let loaderVersion: String?
    }

    /// Parses the full textual contents of a `run.sh` or `run.bat` file
    /// (or any file whose contents reference the launcher's library
    /// path). Returns `nil` when no recognizable engine path is embedded.
    public static func parse(_ text: String) -> Parsed? {
        if let neoforge = parseNeoForge(text) { return neoforge }
        if let forge = parseForge(text) { return forge }
        return nil
    }

    // MARK: - NeoForge

    /// Matches `libraries/net/neoforged/neoforge/<version>/` where
    /// `<version>` is NeoForge's semver-ish scheme: `<mcMinor>.<mcPatch>.<build>`
    /// plus an optional `-beta` / `-rc1` suffix. Example `21.1.95`
    /// corresponds to Minecraft 1.21.1; `20.4.237` → 1.20.4.
    private static func parseNeoForge(_ text: String) -> Parsed? {
        let pattern = #"libraries/net/neoforged/neoforge/(\d+)\.(\d+)\.(\d+)(?:-[A-Za-z0-9.]+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges >= 4 else {
            return nil
        }
        guard let majorRange = Range(match.range(at: 1), in: text),
              let minorRange = Range(match.range(at: 2), in: text),
              let patchRange = Range(match.range(at: 3), in: text) else { return nil }
        let major = String(text[majorRange])
        let minor = String(text[minorRange])
        let patch = String(text[patchRange])
        let fullVersion = "\(major).\(minor).\(patch)"
        // MC version derivation: NeoForge's first two version components map
        // directly to Minecraft 1.<major>.<minor>. `21.1.x` = MC 1.21.1,
        // `20.6.x` = MC 1.20.6. When the minor is 0 it conventionally means
        // the base MC release without a patch (e.g. `21.0.x` → 1.21); keep
        // that normalization so the compat checker matches by major.minor.
        let mcVersion: String = minor == "0" ? "1.\(major)" : "1.\(major).\(minor)"
        return Parsed(engine: .neoforge, minecraftVersion: mcVersion, loaderVersion: fullVersion)
    }

    // MARK: - Forge

    /// Matches `libraries/net/minecraftforge/forge/<mc>-<loader>/` where
    /// Forge's own folder name encodes both versions. Example
    /// `1.20.1-47.3.22` → MC 1.20.1, loader 47.3.22.
    private static func parseForge(_ text: String) -> Parsed? {
        let pattern = #"libraries/net/minecraftforge/forge/(\d+\.\d+(?:\.\d+)?)-(\d+\.\d+\.\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges >= 3 else {
            return nil
        }
        guard let mcRange = Range(match.range(at: 1), in: text),
              let loaderRange = Range(match.range(at: 2), in: text) else { return nil }
        return Parsed(
            engine: .forge,
            minecraftVersion: String(text[mcRange]),
            loaderVersion: String(text[loaderRange])
        )
    }
}
