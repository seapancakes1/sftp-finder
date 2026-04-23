import Foundation
import ZIPFoundation
import MoorCore

/// Packages "about to be replaced" remote jars into a local zip before the
/// installer removes them from the server. The zip lands in `~/Downloads/`
/// with a timestamped name so a user who regrets the update can just unzip
/// it and restore the old jars manually.
public struct ModBackup: Sendable {
    public init() {}

    public func backup(
        targets: [ModUpdatePlan.BackupTarget],
        client: any RemoteFileClient,
        destination: URL,
        onProgress: @Sendable @escaping (Int, Int) -> Void = { _, _ in }
    ) async throws {
        guard !targets.isEmpty else { return }

        let fileManager = FileManager.default
        let workingDir = fileManager.temporaryDirectory.appendingPathComponent(
            "moor-modbackup-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: workingDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workingDir) }

        for (index, target) in targets.enumerated() {
            try Task.checkCancellation()
            // Preserve filenames in the zip root; if two targets shared a
            // filename (unusual across the same mods folder), disambiguate.
            var candidateName = target.filename
            var localURL = workingDir.appendingPathComponent(candidateName)
            var suffix = 1
            while fileManager.fileExists(atPath: localURL.path) {
                candidateName = Self.disambiguate(target.filename, suffix: suffix)
                localURL = workingDir.appendingPathComponent(candidateName)
                suffix += 1
            }
            try await client.downloadFile(at: target.remotePath, to: localURL)
            onProgress(index + 1, targets.count)
        }

        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.zipItem(at: workingDir, to: destination, shouldKeepParent: false)
    }

    /// Default destination for a modpack-update backup: a timestamped zip in
    /// the user's **real** Downloads folder (not Moor's sandboxed container
    /// Downloads, which is what `FileManager.default.urls(for: .downloadsDirectory)`
    /// would hand back and which can't be written to reliably).
    public static func suggestedDestinationURL(
        nickname: String,
        at date: Date = Date()
    ) -> URL {
        let downloads = realDownloadsDirectory()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
        let cleaned = "\(nickname)-modpack-replaced-\(stamp)"
            .replacingOccurrences(of: "/", with: "-")
        return downloads.appendingPathComponent("\(cleaned).zip")
    }

    /// Returns the user's real `~/Downloads` directory, bypassing sandbox
    /// path rewriting. Requires the `com.apple.security.files.downloads.read-write`
    /// entitlement to actually write there.
    public static func realDownloadsDirectory() -> URL {
        if let home = NSHomeDirectoryForUser(NSUserName()) {
            return URL(fileURLWithPath: home).appendingPathComponent("Downloads")
        }
        // Fallback: sandbox-aware home (same as what FileManager would give).
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    private static func disambiguate(_ name: String, suffix: Int) -> String {
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        if ext.isEmpty { return "\(base)-\(suffix)" }
        return "\(base)-\(suffix).\(ext)"
    }
}
