import Foundation

/// Which remote folder a jar-handling flow reads from or writes into.
/// Introduced in M7 to parameterize the Scan + Jar Upload flows across
/// `mods/` (Forge/Fabric/NeoForge) and `plugins/` (Paper/Spigot/Bukkit).
///
/// Keeping this as a flat enum rather than a richer config object because
/// the two targets diverge in workflow (plugins skip classification +
/// update checks) more than they share configuration; the enum lets us
/// switch on it at the call sites without building a polymorphic hierarchy.
public enum JarTarget: String, Sendable, Hashable, CaseIterable {
    case mods
    case plugins

    /// Folder name under the Minecraft server root, e.g. `mods` or `plugins`.
    public var folderName: String {
        switch self {
        case .mods: return "mods"
        case .plugins: return "plugins"
        }
    }

    /// Prefix used for server-side backup folder names written via
    /// `ModBackup.moveToServerBackup`. Kept distinct between targets so
    /// `BackupRotation` prunes each independently — a heavy plugin-scan
    /// cadence can't evict mod-scan backup history by accident.
    public var backupKindPrefix: String {
        switch self {
        case .mods: return "moor-scan-"
        case .plugins: return "moor-plugin-scan-"
        }
    }

    /// `kind` argument passed to `ModBackup.suggestedServerBackupSubfolder`
    /// — controls the `moor-<kind>-<ISO>` folder name.
    public var backupKindSuffix: String {
        switch self {
        case .mods: return "scan"
        case .plugins: return "plugin-scan"
        }
    }

    /// Human-readable noun pair for summary strings. Example:
    /// `"Remove 3 plugins from plugins/"` vs `"Remove 3 mods from mods/"`.
    public var noun: (singular: String, plural: String) {
        switch self {
        case .mods: return ("mod", "mods")
        case .plugins: return ("plugin", "plugins")
        }
    }

    /// "mod" or "plugin" — helper for the common case of picking between
    /// the two singulars.
    public func nounFor(count: Int) -> String {
        count == 1 ? noun.singular : noun.plural
    }
}
