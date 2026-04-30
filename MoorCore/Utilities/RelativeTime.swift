import Foundation

/// Compact relative-time formatter ("just now", "2m ago", "1h ago",
/// "yesterday", "Apr 15") used by surface-level UI labels that need a small
/// but human-meaningful timestamp. Deterministic — accepts an explicit `now`
/// so tests don't rely on wall-clock.
public enum RelativeTime {
    public static func short(_ date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)

        // Future dates (clock skew, FPE wrote a timestamp slightly ahead of
        // the main app's read): treat as "just now" rather than "in 3s".
        if elapsed < 30 { return "just now" }
        if elapsed < 60 {
            let s = Int(elapsed.rounded())
            return "\(s)s ago"
        }
        if elapsed < 3600 {
            let m = Int(elapsed / 60)
            return "\(m)m ago"
        }
        if elapsed < 24 * 3600 {
            let h = Int(elapsed / 3600)
            return "\(h)h ago"
        }
        if elapsed < 48 * 3600 {
            return "yesterday"
        }
        if elapsed < 7 * 24 * 3600 {
            let d = Int(elapsed / (24 * 3600))
            return "\(d)d ago"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }
}
