import Foundation

/// Which specific Minecraft user-list file a discovered config is, if
/// any. All five share the same JSON-array-of-objects shape but with
/// different per-entry fields; we render a dedicated editor per kind so
/// the UI can show the right columns (op level, ban reason, etc.)
/// instead of a generic "edit JSON" view.
///
/// Format references (vanilla docs, matching Paper/Forge/NeoForge):
/// - `ops.json` — `{uuid, name, level (1–4), bypassesPlayerLimit}`
/// - `whitelist.json` — `{uuid, name}`
/// - `banned-players.json` — `{uuid, name, created, source, expires, reason}`
/// - `banned-ips.json` — `{ip, created, source, expires, reason}`
/// - `usercache.json` — `{name, uuid, expiresOn}` (cache — read-only)
public enum PlayerListFormat: String, Sendable, Hashable, CaseIterable {
    case ops
    case whitelist
    case bannedPlayers
    case bannedIPs
    case userCache

    public static func forFilename(_ filename: String) -> PlayerListFormat? {
        switch (filename as NSString).lastPathComponent.lowercased() {
        case "ops.json":             return .ops
        case "whitelist.json":       return .whitelist
        case "banned-players.json":  return .bannedPlayers
        case "banned-ips.json":      return .bannedIPs
        case "usercache.json":       return .userCache
        default:                     return nil
        }
    }

    /// True when adding/removing entries is meaningful. `.userCache` is
    /// a runtime-managed cache — vanilla rewrites it — so we render
    /// it read-only rather than encouraging edits that would get
    /// clobbered on the next connection.
    public var isEditable: Bool {
        switch self {
        case .ops, .whitelist, .bannedPlayers, .bannedIPs: return true
        case .userCache: return false
        }
    }

    /// Does each entry's primary identifier come from a Minecraft
    /// player (needs Mojang UUID lookup to Add) or from an IP address?
    public var primaryIdentifier: PrimaryIdentifier {
        switch self {
        case .bannedIPs: return .ip
        default:          return .player
        }
    }

    public enum PrimaryIdentifier { case player, ip }

    /// Human-readable title for the editor header.
    public var displayTitle: String {
        switch self {
        case .ops: return "Operators"
        case .whitelist: return "Whitelist"
        case .bannedPlayers: return "Banned players"
        case .bannedIPs: return "Banned IPs"
        case .userCache: return "User cache"
        }
    }

    /// Help copy shown under the title.
    public var helpText: String {
        switch self {
        case .ops:
            return "Server operators. Level 4 = full control; 1 = moderator. Takes effect on restart."
        case .whitelist:
            return "Players allowed on the server when `white-list=true` in server.properties."
        case .bannedPlayers:
            return "Banned players. Vanilla enforces bans at login."
        case .bannedIPs:
            return "Banned IP addresses. Useful for blocking repeat offenders when usernames rotate."
        case .userCache:
            return "Minecraft's internal name and UUID cache. Read-only. The server rewrites it whenever players join."
        }
    }
}
