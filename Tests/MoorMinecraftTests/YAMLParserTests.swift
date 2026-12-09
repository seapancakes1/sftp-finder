import XCTest
@testable import MoorMinecraft

final class YAMLParserTests: XCTestCase {

    func test_flatKeyValueScalars() {
        let file = YAMLParser.parse(
            path: "config.yml",
            text: """
            prefix: '[Admin]'
            max-players: 20
            pvp: true
            """
        )
        let map = Dictionary(uniqueKeysWithValues: file.entries.map { ($0.displayKey, $0.value) })
        XCTAssertEqual(map["prefix"], .string("[Admin]"))
        XCTAssertEqual(map["max-players"], .int(20))
        XCTAssertEqual(map["pvp"], .bool(true))
    }

    func test_nestedMapsViaIndentation() {
        let file = YAMLParser.parse(
            path: "paper.yml",
            text: """
            settings:
              chunk-system:
                worker-threads: 4
              velocity-support:
                enabled: true
            """
        )
        let keys = Set(file.entries.map(\.displayKey))
        XCTAssertTrue(keys.contains("settings.chunk-system.worker-threads"))
        XCTAssertTrue(keys.contains("settings.velocity-support.enabled"))
    }

    func test_doubleQuotedStringPreserved() {
        let file = YAMLParser.parse(
            path: "c.yml",
            text: #"motd: "Welcome to the server!""#
        )
        XCTAssertEqual(file.entries.first?.value, .string("Welcome to the server!"))
    }

    func test_yesAndNoParseAsBool() {
        let file = YAMLParser.parse(
            path: "c.yml",
            text: """
            pvp: yes
            nether: no
            """
        )
        XCTAssertEqual(file.entries[0].value, .bool(true))
        XCTAssertEqual(file.entries[1].value, .bool(false))
    }

    func test_flowSequenceOfStrings() {
        let file = YAMLParser.parse(
            path: "c.yml",
            text: "worlds: [world, world_nether, world_the_end]"
        )
        if case .array(let items) = file.entries.first?.value {
            XCTAssertEqual(items.count, 3)
            XCTAssertEqual(items[0], .string("world"))
        } else {
            XCTFail("expected array")
        }
    }

    func test_commentsAndBlanksPreservedAcrossRoundTrip() throws {
        let source = """
        # Top comment
        enabled: true

        # Section
        pvp: false
        """
        let file = YAMLParser.parse(path: "c.yml", text: source)
        let out = try YAMLParser.serialize(original: file, updatedValues: [:])
        XCTAssertEqual(out, source)
    }

    func test_editSingleKeyChangesOnlyThatLine() throws {
        let source = """
        enabled: true
        radius: 8
        name: default
        """
        let file = YAMLParser.parse(path: "c.yml", text: source)
        let out = try YAMLParser.serialize(
            original: file,
            updatedValues: ["enabled": .bool(false)]
        )
        XCTAssertEqual(out, """
        enabled: false
        radius: 8
        name: default
        """)
    }

    func test_editNestedKeyPreservesSiblings() throws {
        let source = """
        settings:
          worker-threads: 4
          keep-spawn-loaded: true
        """
        let file = YAMLParser.parse(path: "c.yml", text: source)
        let out = try YAMLParser.serialize(
            original: file,
            updatedValues: ["settings.worker-threads": .int(8)]
        )
        XCTAssertTrue(out.contains("worker-threads: 8"))
        XCTAssertTrue(out.contains("keep-spawn-loaded: true"))
    }

    func test_trailingCommentPreservedOnEdit() throws {
        let source = "radius: 8  # in chunks\n"
        let file = YAMLParser.parse(path: "c.yml", text: source)
        let out = try YAMLParser.serialize(
            original: file,
            updatedValues: ["radius": .int(16)]
        )
        XCTAssertTrue(out.contains("radius: 16"))
        XCTAssertTrue(out.contains("# in chunks"))
    }

    func test_anchorsDegradeToUnknown() {
        let source = """
        base: &defaults
          pvp: true
        world:
          <<: *defaults
          name: main
        """
        let file = YAMLParser.parse(path: "c.yml", text: source)
        XCTAssertEqual(file.format, .unknown)
    }

    func test_multiDocumentDegradesToUnknown() {
        let file = YAMLParser.parse(
            path: "c.yml",
            text: "a: 1\n---\nb: 2\n"
        )
        XCTAssertEqual(file.format, .unknown)
    }

    func test_blockScalarEntryIsReadOnlyAndSiblingsStayEditable() throws {
        let source = "description: |\n  This is a\n  multi-line string.\nradius: 8\n"
        let file = YAMLParser.parse(path: "c.yml", text: source)
        XCTAssertEqual(file.format, .yaml)
        XCTAssertEqual(file.entry(forDisplayKey: "description")?.isEditable, false)
        XCTAssertEqual(file.entry(forDisplayKey: "radius")?.value, .int(8))
        XCTAssertThrowsError(try YAMLParser.serialize(original: file, updatedValues: ["description": .string("x")]))
        let out = try YAMLParser.serialize(original: file, updatedValues: ["radius": .int(9)])
        XCTAssertEqual(out, source.replacingOccurrences(of: "radius: 8", with: "radius: 9"))
    }

    func test_urlValueWithColonNotSplit() {
        // `key: http://x/y` — the second `:` is inside the value, not a
        // key separator. The separator finder requires `: ` (or EOL) so
        // the URL's `:` doesn't split.
        let file = YAMLParser.parse(
            path: "c.yml",
            text: "url: http://example.com"
        )
        XCTAssertEqual(file.entries.first?.displayKey, "url")
        XCTAssertEqual(file.entries.first?.value, .string("http://example.com"))
    }

    func test_stringNeedingQuotingGetsQuotedOnEmit() throws {
        let file = YAMLParser.parse(path: "c.yml", text: "name: hello\n")
        let out = try YAMLParser.serialize(
            original: file,
            updatedValues: ["name": .string("value: with colon")]
        )
        XCTAssertTrue(out.contains("\"value: with colon\""))
    }

    func test_unknownKeyThrowsInsteadOfSilentlyAppending() {
        let file = YAMLParser.parse(path: "c.yml", text: "enabled: true\n")
        XCTAssertThrowsError(try YAMLParser.serialize(original: file, updatedValues: ["new-key": .int(42)])) {
            XCTAssertEqual($0 as? ConfigEditError, .keyNotFound("new-key"))
        }
    }
}
