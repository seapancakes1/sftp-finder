import Foundation
import MoorCore

/// Pure-function engine classification from a list of filenames + directory
/// names seen at a server's root. Extracted out of the detector so it's
/// trivially testable without spinning up a `RemoteFileClient`.
///
/// Precedence when multiple evidence types match:
///   neoforge > forge > fabric > paper > spigot > vanilla
///
/// Returns `nil` when no evidence matches any known engine.
public enum EngineClassifier {
    /// Classify a server root listing. `names` is the case-preserved list of
    /// top-level entries (both files and directories).
    public static func classify(names: [String], directoryNames: Set<String>) -> MinecraftDetection.Engine? {
        let lower = names.map { $0.lowercased() }

        // NeoForge checked before Forge because "neoforge-<ver>.jar" contains
        // the substring "forge-" and would otherwise misclassify.
        if lower.contains(where: { $0.hasPrefix("neoforge-") && $0.hasSuffix(".jar") }) {
            return .neoforge
        }
        if lower.contains(where: { $0.hasPrefix("forge-") && $0.hasSuffix(".jar") }) {
            return .forge
        }
        if lower.contains("fabric-server-launch.jar")
            || directoryNames.contains(".fabric") {
            return .fabric
        }
        if lower.contains(where: { $0.hasPrefix("paper-") && $0.hasSuffix(".jar") })
            || lower.contains(where: { $0.hasPrefix("paper") && $0.hasSuffix(".jar") }) {
            return .paper
        }
        if lower.contains(where: { $0.hasPrefix("spigot") && $0.hasSuffix(".jar") }) {
            return .spigot
        }
        if lower.contains(where: { $0.hasPrefix("minecraft_server") && $0.hasSuffix(".jar") }) {
            return .vanilla
        }
        return nil
    }
}
