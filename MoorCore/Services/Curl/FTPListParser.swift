import Foundation

/// Parses Unix-style FTP `LIST` output into `RemoteFile` entries.
///
/// Most FTP servers default to Unix long-listing format regardless of their
/// OS: `drwxr-xr-x  2 owner group  4096 Apr 22 14:33 name`. MLSD would be
/// better (machine-readable, RFC 3659), but requires explicit `CURLOPT_CUSTOMREQUEST`
/// and isn't universally supported — out of scope for v1.
///
/// Unparseable lines are skipped rather than failing the whole listing: one
/// weird entry (e.g. from a directory that contains a socket or a message
/// from a banner-chatty server) shouldn't blank the folder in Finder.
public enum FTPListParser {
    public static func parseUnixListing(_ raw: String, parentPath: String) -> [RemoteFile] {
        raw
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
            .compactMap { parseLine($0, parentPath: parentPath) }
    }

    /// The name and target of a symlink line ("lrwxrwxrwx ... name -> target"),
    /// nil for any other line. A name that itself contains " -> " is split at
    /// the first one, so it reads wrong; LIST gives no way to tell.
    static func symlink(inLine rawLine: String) -> (name: String, target: String)? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.first == "l" else { return nil }
        let tokens = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
        guard tokens.count == 9, let arrow = tokens[8].range(of: " -> ") else { return nil }
        let name = String(tokens[8][..<arrow.lowerBound])
        let target = String(tokens[8][arrow.upperBound...])
        guard !name.isEmpty, !target.isEmpty else { return nil }
        return (name, target)
    }

    static func parseLine(_ rawLine: String, parentPath: String) -> RemoteFile? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return nil }
        // Some servers prefix the listing with "total N".
        if line.hasPrefix("total ") { return nil }

        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 9 else { return nil }

        let perms = tokens[0]
        guard perms.count >= 10, let typeChar = perms.first else { return nil }
        let isDirectory = (typeChar == "d")
        let isRegular = (typeChar == "-")
        let isSymlink = (typeChar == "l")
        // Skip sockets, pipes, devices.
        if !isDirectory && !isRegular && !isSymlink { return nil }

        guard let size = Int64(tokens[4]) else { return nil }

        let modified = parseDate(month: tokens[5], day: tokens[6], last: tokens[7])

        var name = tokens[8...].joined(separator: " ")
        if isSymlink, let arrow = name.range(of: " -> ") {
            name = String(name[..<arrow.lowerBound])
        }
        if name == "." || name == ".." { return nil }

        let permBits = parsePermBits(perms)
        let fullPath = parentPath.hasSuffix("/") ? parentPath + name : parentPath + "/" + name

        return RemoteFile(
            path: fullPath,
            name: name,
            size: size,
            modifiedAt: modified,
            isDirectory: isDirectory,
            permissions: permBits
        )
    }

    private static func parseDate(month: String, day: String, last: String) -> Date? {
        // "last" is either "HH:MM" (this year) or "YYYY" (old file).
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current

        let monthMap: [String: Int] = [
            "Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
            "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12
        ]
        guard let m = monthMap[month], let d = Int(day) else { return nil }

        if last.contains(":") {
            // Recent file: this year (or last year if that would be in the future).
            let timeParts = last.split(separator: ":").map { Int($0) ?? -1 }
            guard timeParts.count == 2, timeParts[0] >= 0, timeParts[1] >= 0 else { return nil }
            let now = Date()
            let currentYear = calendar.component(.year, from: now)
            var comps = DateComponents(year: currentYear, month: m, day: d, hour: timeParts[0], minute: timeParts[1])
            guard let candidate = calendar.date(from: comps) else { return nil }
            if candidate > now {
                comps.year = currentYear - 1
                return calendar.date(from: comps)
            }
            return candidate
        } else {
            guard let year = Int(last) else { return nil }
            let comps = DateComponents(year: year, month: m, day: d)
            return calendar.date(from: comps)
        }
    }

    /// Converts `rwxr-xr-x` (positions 1-9 of the perms field) to a POSIX octal bitmask.
    private static func parsePermBits(_ field: String) -> UInt16? {
        guard field.count >= 10 else { return nil }
        let chars = Array(field.dropFirst())  // drop type char
        let groups: [(r: Character, w: Character, x: Character, shift: UInt16)] = [
            (chars[0], chars[1], chars[2], 6),
            (chars[3], chars[4], chars[5], 3),
            (chars[6], chars[7], chars[8], 0)
        ]
        var bits: UInt16 = 0
        for g in groups {
            if g.r == "r" { bits |= (4 << g.shift) }
            if g.w == "w" { bits |= (2 << g.shift) }
            // Treat setuid/setgid/sticky chars as executable for our purposes.
            if g.x == "x" || g.x == "s" || g.x == "t" { bits |= (1 << g.shift) }
        }
        return bits
    }
}
