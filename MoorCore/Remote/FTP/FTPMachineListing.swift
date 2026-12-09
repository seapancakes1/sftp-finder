import Foundation

/// Parser for RFC 3659 machine-readable listings (MLSD output lines and the
/// fact line inside an MLST reply).
///
/// A line is `fact=value;fact=value; name`. Fact names are case-insensitive.
/// The name is everything after the first space, so it may contain spaces.
enum FTPMachineListing {
    struct Entry: Equatable {
        var name: String
        var facts: [String: String]   // keys lowercased
        /// `.symlink` when the server marked the entry as a link; callers may
        /// resolve it to the target's kind.
        var kind: RemoteItemKind
        var size: Int64
        var modifiedAt: Date?
        var permissions: UInt16?

        var isSymlink: Bool { kind == .symlink }
    }

    /// Parses one line. Returns nil for blank lines, malformed lines, the
    /// `cdir` / `pdir` pseudo-entries, and `.` / `..`.
    static func parseLine(_ rawLine: String) -> Entry? {
        var line = rawLine
        while let last = line.last, last.isNewline { line.removeLast() }
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let space = line.firstIndex(of: " ") else { return nil }
        let factsPart = line[line.startIndex..<space]
        let name = String(line[line.index(after: space)...])
        guard !name.isEmpty, name != ".", name != ".." else { return nil }

        var facts: [String: String] = [:]
        for piece in factsPart.split(separator: ";", omittingEmptySubsequences: true) {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            let key = piece[piece.startIndex..<eq].lowercased()
            let value = String(piece[piece.index(after: eq)...])
            facts[key] = value
        }
        guard let rawType = facts["type"] else { return nil }
        let kind: RemoteItemKind
        let loweredType = rawType.lowercased()
        switch loweredType {
        case "file": kind = .file
        case "dir": kind = .directory
        case "cdir", "pdir": return nil
        default:
            // "OS.unix=slink:<target>" and "OS.unix=symlink" are how servers
            // such as ProFTPD and Pure-FTPd mark symlinks.
            if loweredType.hasPrefix("os.unix=slink") || loweredType.hasPrefix("os.unix=symlink") {
                kind = .symlink
            } else {
                kind = .other
            }
        }

        // Directories sometimes report `sizd` instead of `size`.
        let sizeText = facts["size"] ?? facts["sizd"]
        let size = sizeText.flatMap { Int64($0) } ?? 0

        var permissions: UInt16?
        if let mode = facts["unix.mode"], let bits = UInt16(mode, radix: 8) {
            permissions = bits & 0o7777
        }

        return Entry(name: name, facts: facts, kind: kind, size: size,
                     modifiedAt: facts["modify"].flatMap(parseTimestamp), permissions: permissions)
    }

    /// Parses a whole MLSD body.
    static func parse(_ text: String) -> [Entry] {
        text.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
    }

    /// `YYYYMMDDHHMMSS[.sss]` in UTC, truncated to whole seconds.
    static func parseTimestamp(_ value: String) -> Date? {
        let whole = value.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? value
        guard whole.count == 14, whole.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let digits = Array(whole.utf8).map { Int($0) - 48 }
        func num(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        var comps = DateComponents()
        comps.year = num(0..<4); comps.month = num(4..<6); comps.day = num(6..<8)
        comps.hour = num(8..<10); comps.minute = num(10..<12); comps.second = num(12..<14)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar.date(from: comps)
    }

    /// Extracts the fact line from the control-connection lines of an MLST
    /// reply (`250- Listing`, ` facts name`, `250 End`). The fact line is the
    /// one that starts with a single space.
    static func parseMLSTReply(_ lines: [String]) -> Entry? {
        for line in lines where line.hasPrefix(" ") {
            if let entry = parseLine(String(line.dropFirst())) { return entry }
        }
        return nil
    }
}
