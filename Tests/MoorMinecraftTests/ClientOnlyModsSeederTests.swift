import XCTest
@testable import MoorMinecraft

/// Env-gated helper that pulls the current Modrinth list of server-side
/// "unsupported" projects and overwrites `MoorMinecraft/Resources/ClientOnlyMods.json`
/// in the source tree.
///
/// Run manually when you want to refresh the bundled DB:
///
/// ```bash
/// MOOR_SEED_CLIENT_ONLY_MODS=1 xcodebuild test -scheme Moor \
///   -only-testing:MoorMinecraftTests/ClientOnlyModsSeederTests/test_seedFromLiveModrinth
/// ```
///
/// Skipped by default so CI / normal test runs don't hit Modrinth's API on
/// every invocation. The output JSON is committed to the repo — each entry
/// traces back to a real Modrinth project (no fabrication).
final class ClientOnlyModsSeederTests: XCTestCase {
    func test_seedFromLiveModrinth() async throws {
        // Accept either MOOR_SEED_CLIENT_ONLY_MODS (dev-shell export) or
        // the Xcode-convention TEST_RUNNER_MOOR_SEED_CLIENT_ONLY_MODS prefix
        // (xcodebuild test doesn't always propagate bare env vars into the
        // test runner process).
        let env = ProcessInfo.processInfo.environment
        let flag = env["MOOR_SEED_CLIENT_ONLY_MODS"] ?? env["TEST_RUNNER_MOOR_SEED_CLIENT_ONLY_MODS"]
        NSLog("[seeder] MOOR_SEED_CLIENT_ONLY_MODS=\(flag ?? "nil")")
        try XCTSkipIf(
            flag == nil,
            "Set MOOR_SEED_CLIENT_ONLY_MODS=1 to actually hit Modrinth and overwrite the bundled JSON."
        )

        let client = ModrinthClient(userAgent: ModrinthClient.defaultUserAgent)
        let limitString = env["MOOR_SEED_LIMIT"] ?? env["TEST_RUNNER_MOOR_SEED_LIMIT"] ?? "100"
        let entryLimit = Int(limitString) ?? 100

        // 1. Search Modrinth for projects flagged server_side: "unsupported".
        let search = try await client.search(
            facets: [["server_side:unsupported"]],
            index: "downloads",
            offset: 0,
            limit: entryLimit
        )

        // 2. For each hit, pull its Project + version list, collapse filenames
        //    and SHA-1 hashes.
        var entries: [ClientOnlyModEntry] = []
        let now = Date()
        for hit in search.hits {
            do {
                let versions = try await client.getProjectVersions(projectID: hit.projectID)
                var hashes: Set<String> = []
                var prefixes: Set<String> = []
                for version in versions {
                    for file in version.files {
                        hashes.insert(file.hashes.sha1.lowercased())
                        let prefix = ModFilenameMatcher.parse(file.filename).prefix.lowercased()
                        if !prefix.isEmpty { prefixes.insert(prefix) }
                    }
                }
                entries.append(ClientOnlyModEntry(
                    projectID: hit.projectID,
                    slug: hit.slug,
                    title: hit.title,
                    knownSHA1Hashes: hashes.sorted(),
                    filenamePrefixes: prefixes.sorted(),
                    lastUpdated: now
                ))
            } catch {
                NSLog("[seeder] skipping \(hit.slug): \(error)")
                continue
            }
        }

        // 3. Encode + write. Path is relative to this test file so a
        //    plain repo checkout works without env tweaking.
        let thisFileURL = URL(fileURLWithPath: #file)
        let repoRoot = thisFileURL
            .deletingLastPathComponent()         // MoorMinecraftTests
            .deletingLastPathComponent()         // Tests
            .deletingLastPathComponent()         // repo root
        let destination = repoRoot
            .appendingPathComponent("MoorMinecraft")
            .appendingPathComponent("Resources")
            .appendingPathComponent("ClientOnlyMods.json")

        struct Wrapper: Encodable {
            let version: Int
            let entries: [ClientOnlyModEntry]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Wrapper(version: 1, entries: entries))
        try data.write(to: destination)

        NSLog("[seeder] wrote \(entries.count) entries to \(destination.path)")
        XCTAssertFalse(entries.isEmpty, "Seeder should produce non-empty DB when hitting a live API")
    }
}
