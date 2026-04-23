import XCTest
@testable import MoorMinecraft

final class PlayerListFileTests: XCTestCase {

    func test_parsesOpsJson() throws {
        let json = """
        [
          {
            "uuid": "069a79f4-44e9-4726-a5be-fca90e38aaf5",
            "name": "Notch",
            "level": 4,
            "bypassesPlayerLimit": false
          }
        ]
        """
        let file = try PlayerListFile.parse(format: .ops, text: json)
        XCTAssertEqual(file.entries.count, 1)
        let entry = file.entries[0]
        XCTAssertEqual(entry.name, "Notch")
        XCTAssertEqual(entry.uuid, "069a79f4-44e9-4726-a5be-fca90e38aaf5")
        XCTAssertEqual(entry.level, 4)
        XCTAssertEqual(entry.bypassesPlayerLimit, false)
    }

    func test_parsesWhitelistJson() throws {
        let json = """
        [
          {"uuid": "069a79f4-44e9-4726-a5be-fca90e38aaf5", "name": "Notch"},
          {"uuid": "853c80ef-3c37-49fd-aa49-938b674adae6", "name": "jeb_"}
        ]
        """
        let file = try PlayerListFile.parse(format: .whitelist, text: json)
        XCTAssertEqual(file.entries.count, 2)
        XCTAssertEqual(file.entries.map(\.name), ["Notch", "jeb_"])
    }

    func test_parsesBannedPlayersJson() throws {
        let json = """
        [{
          "uuid": "abc-def",
          "name": "Baddy",
          "created": "2023-01-01 12:00:00 +0000",
          "source": "Server",
          "expires": "forever",
          "reason": "Griefing"
        }]
        """
        let file = try PlayerListFile.parse(format: .bannedPlayers, text: json)
        XCTAssertEqual(file.entries.first?.reason, "Griefing")
        XCTAssertEqual(file.entries.first?.expires, "forever")
    }

    func test_parsesBannedIPsJson() throws {
        let json = """
        [{
          "ip": "192.168.1.1",
          "created": "2023-01-01 12:00:00 +0000",
          "source": "Server",
          "expires": "forever",
          "reason": "Spammer"
        }]
        """
        let file = try PlayerListFile.parse(format: .bannedIPs, text: json)
        XCTAssertEqual(file.entries.first?.ip, "192.168.1.1")
        XCTAssertNil(file.entries.first?.name)
    }

    func test_parsesEmptyArray() throws {
        let file = try PlayerListFile.parse(format: .ops, text: "[]")
        XCTAssertTrue(file.entries.isEmpty)
    }

    func test_parsesWhitespaceOnlyAsEmpty() throws {
        // Vanilla sometimes writes a lone newline. Treat as empty.
        let file = try PlayerListFile.parse(format: .ops, text: "\n  \n")
        XCTAssertTrue(file.entries.isEmpty)
    }

    func test_rejectsNonArrayRoot() {
        XCTAssertThrowsError(try PlayerListFile.parse(format: .ops, text: "{\"foo\": 1}")) { err in
            XCTAssertEqual(err as? PlayerListError, .notAnArray)
        }
    }

    func test_rejectsNonObjectEntry() {
        XCTAssertThrowsError(try PlayerListFile.parse(format: .ops, text: "[1, 2, 3]")) { err in
            XCTAssertEqual(err as? PlayerListError, .entryNotAnObject)
        }
    }

    func test_roundTripPreservesKnownFields() throws {
        let json = """
        [{"uuid":"069a79f4-44e9-4726-a5be-fca90e38aaf5","name":"Notch","level":4,"bypassesPlayerLimit":false}]
        """
        let file = try PlayerListFile.parse(format: .ops, text: json)
        let serialized = file.serialize()
        // Re-parse and check fields survive.
        let reparsed = try PlayerListFile.parse(format: .ops, text: serialized)
        XCTAssertEqual(reparsed.entries.count, 1)
        XCTAssertEqual(reparsed.entries[0].name, "Notch")
        XCTAssertEqual(reparsed.entries[0].uuid, "069a79f4-44e9-4726-a5be-fca90e38aaf5")
        XCTAssertEqual(reparsed.entries[0].level, 4)
        XCTAssertEqual(reparsed.entries[0].bypassesPlayerLimit, false)
    }

    func test_appendAddsEntryAtEnd() throws {
        var file = try PlayerListFile.parse(format: .whitelist, text: "[]")
        file.append(PlayerListFile.Entry(raw: [
            "uuid": .string("069a79f4-44e9-4726-a5be-fca90e38aaf5"),
            "name": .string("Notch")
        ]))
        XCTAssertEqual(file.entries.count, 1)
        XCTAssertEqual(file.entries[0].name, "Notch")
    }

    func test_removeDropsMatchingID() throws {
        var file = try PlayerListFile.parse(format: .whitelist, text: """
        [
          {"uuid":"a","name":"A"},
          {"uuid":"b","name":"B"}
        ]
        """)
        let firstID = file.entries[0].id
        file.remove(id: firstID)
        XCTAssertEqual(file.entries.count, 1)
        XCTAssertEqual(file.entries[0].name, "B")
    }

    func test_serializeOfEmptyFile() {
        let file = PlayerListFile(format: .ops, entries: [])
        let out = file.serialize()
        XCTAssertTrue(out.trimmingCharacters(in: .whitespacesAndNewlines) == "[]",
                      "expected `[]`, got: \(out)")
    }

    // MARK: - PlayerListFormat

    func test_recognizesVanillaFilenames() {
        XCTAssertEqual(PlayerListFormat.forFilename("ops.json"), .ops)
        XCTAssertEqual(PlayerListFormat.forFilename("whitelist.json"), .whitelist)
        XCTAssertEqual(PlayerListFormat.forFilename("banned-players.json"), .bannedPlayers)
        XCTAssertEqual(PlayerListFormat.forFilename("banned-ips.json"), .bannedIPs)
        XCTAssertEqual(PlayerListFormat.forFilename("usercache.json"), .userCache)
    }

    func test_unknownFilenameReturnsNil() {
        XCTAssertNil(PlayerListFormat.forFilename("server.properties"))
        XCTAssertNil(PlayerListFormat.forFilename("paper-global.yml"))
        XCTAssertNil(PlayerListFormat.forFilename("random.json"))
    }

    func test_filenameMatchIsBasenameBased() {
        // Full path → still matches by basename.
        XCTAssertEqual(PlayerListFormat.forFilename("/srv/mc/ops.json"), .ops)
    }

    func test_userCacheIsReadOnly() {
        XCTAssertFalse(PlayerListFormat.userCache.isEditable)
        XCTAssertTrue(PlayerListFormat.ops.isEditable)
        XCTAssertTrue(PlayerListFormat.whitelist.isEditable)
    }

    func test_bannedIPsUsesIPIdentifier() {
        XCTAssertEqual(PlayerListFormat.bannedIPs.primaryIdentifier, .ip)
        XCTAssertEqual(PlayerListFormat.ops.primaryIdentifier, .player)
    }
}
