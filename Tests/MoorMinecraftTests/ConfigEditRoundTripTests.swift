import XCTest
@testable import MoorMinecraft

/// Round-trip guarantees for the structured config editor: one edit
/// changes only the bytes of that value; no edit changes nothing; an edit
/// that can't be applied throws.
final class ConfigEditRoundTripTests: XCTestCase {

    // MARK: - Helpers

    private func value(_ file: ConfigFile, _ key: String, line: UInt = #line) -> ConfigValue? {
        file.entry(forDisplayKey: key)?.value
    }

    /// Applies one edit through `ConfigEditor` (which also re-parses and
    /// verifies) and returns the new text.
    private func edit(
        _ text: String,
        format: ConfigFormat,
        _ key: String,
        _ newValue: ConfigValue,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let parsed = ConfigEditor.parse(path: "x", text: text, format: format)
        XCTAssertEqual(parsed.format, format, "fixture should stay structured", file: file, line: line)
        return try ConfigEditor.apply(file: parsed, updatedValues: [key: newValue])
    }

    private func crlf(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: "\r\n") }

    // MARK: - .properties (P4)

    private let serverProperties = """
    #Minecraft server properties
    #Sun Dec 07 10:00:00 UTC 2026
    accepts-transfers=false
    difficulty=easy
    enable-rcon=true
    level-name=world
    level-seed=
    max-players=20
    motd=Welcome #1 server
    online-mode=true
    rcon.password=ab#cd
    server-port=25565
    white-list=false
    """

    func test_properties_hashInsideValueIsNotAComment() {
        let file = JavaPropertiesParser.parse(path: "server.properties", text: serverProperties)
        XCTAssertEqual(value(file, "motd"), .string("Welcome #1 server"))
        XCTAssertEqual(value(file, "rcon.password"), .string("ab#cd"))
        XCTAssertNil(file.entry(forDisplayKey: "motd")?.trailingComment)
    }

    func test_properties_editingAnotherKeyLeavesHashValuesByteIdentical() throws {
        let out = try edit(serverProperties, format: .javaProperties, "max-players", .int(40))
        XCTAssertEqual(out, serverProperties.replacingOccurrences(of: "max-players=20", with: "max-players=40"))
    }

    func test_properties_editingHashValueChangesOnlyThatValue() throws {
        let out = try edit(serverProperties, format: .javaProperties, "motd", .string("Hello #2 world"))
        XCTAssertEqual(out, serverProperties.replacingOccurrences(of: "Welcome #1 server", with: "Hello #2 world"))
        let out2 = try edit(serverProperties, format: .javaProperties, "rcon.password", .string("x#y!z"))
        XCTAssertEqual(out2, serverProperties.replacingOccurrences(of: "ab#cd", with: "x#y!z"))
    }

    func test_properties_crlfSurvivesEdit() throws {
        let source = crlf(serverProperties) + "\r\n"
        let out = try edit(source, format: .javaProperties, "difficulty", .string("hard"))
        XCTAssertEqual(out, source.replacingOccurrences(of: "difficulty=easy", with: "difficulty=hard"))
        XCTAssertFalse(out.replacingOccurrences(of: "\r\n", with: "").contains("\n"), "no bare LF introduced")
    }

    func test_properties_emptyValueCanBeEdited() throws {
        let out = try edit(serverProperties, format: .javaProperties, "level-seed", .string("12345"))
        XCTAssertEqual(out, serverProperties.replacingOccurrences(of: "level-seed=\n", with: "level-seed=12345\n"))
    }

    func test_properties_commentOnlyAtFirstNonWhitespaceCharacter() {
        let text = "  # indented comment\n! bang\nkey=a # b ! c\n"
        let file = JavaPropertiesParser.parse(path: "x.properties", text: text)
        XCTAssertEqual(file.entries.count, 1)
        XCTAssertEqual(value(file, "key"), .string("a # b ! c"))
    }

    func test_properties_continuationLinesAndEscapes() throws {
        let text = "motd=Line one \\\n    line two\npath=C\\:\\\\mc\\\\world\nkey\\=eq=v\nhash=\\#not-comment\nlast=1\n"
        let file = JavaPropertiesParser.parse(path: "x.properties", text: text)
        XCTAssertEqual(value(file, "motd"), .string("Line one line two"))
        XCTAssertEqual(value(file, "path"), .string("C:\\mc\\world"))
        XCTAssertEqual(value(file, "key=eq"), .string("v"))
        XCTAssertEqual(value(file, "hash"), .string("#not-comment"))
        // Untouched entries survive an edit elsewhere, byte for byte.
        let out = try edit(text, format: .javaProperties, "last", .int(2))
        XCTAssertEqual(out, text.replacingOccurrences(of: "last=1", with: "last=2"))
        // Editing the continued value replaces all of its lines.
        let out2 = try edit(text, format: .javaProperties, "motd", .string("short"))
        XCTAssertEqual(out2, text.replacingOccurrences(of: "Line one \\\n    line two", with: "short"))
    }

    func test_properties_keyWithoutSeparatorAndDuplicatesAreReadOnly() {
        let file = JavaPropertiesParser.parse(path: "x.properties", text: "lonely\na=1\na=2\n")
        XCTAssertEqual(file.entry(forDisplayKey: "lonely")?.isEditable, false)
        XCTAssertTrue(file.entries.filter { $0.displayKey == "a" }.allSatisfy { !$0.isEditable })
        XCTAssertThrowsError(try JavaPropertiesParser.serialize(original: file, updatedValues: ["a": .int(3)]))
    }

    // MARK: - YAML (P1)

    private let paperGlobal = """
    # Paper global configuration
    _version: 29
    chunk-system:
      worker-threads: -1 # auto
      io-threads: 'two'
    worlds:
      - name: world
        pvp: true
        radius: 8
      - name: world_nether
        pvp: false
        radius: 4
        # nether tuning
        tags:
          - hot
          - dark
    allowed:
    - alpha
    - beta
    motd: "Hello \\"there\\""
    spawn: [1, 2, 3]
    """

    func test_yaml_listOfMapsParsesWithIndexPaths() {
        let file = YAMLParser.parse(path: "paper-global.yml", text: paperGlobal)
        XCTAssertEqual(file.format, .yaml)
        XCTAssertEqual(value(file, "worlds.0.name"), .string("world"))
        XCTAssertEqual(value(file, "worlds.1.radius"), .int(4))
        XCTAssertEqual(value(file, "worlds.1.tags.1"), .string("dark"))
        XCTAssertEqual(value(file, "allowed.1"), .string("beta"))
    }

    func test_yaml_editingOneListItemDoesNotRewriteSiblings() throws {
        let out = try edit(paperGlobal, format: .yaml, "worlds.1.radius", .int(6))
        XCTAssertEqual(out, paperGlobal.replacingOccurrences(of: "radius: 4", with: "radius: 6"))
        let out2 = try edit(paperGlobal, format: .yaml, "worlds.0.pvp", .bool(false))
        XCTAssertEqual(out2, paperGlobal.replacingOccurrences(of: "name: world\n    pvp: true", with: "name: world\n    pvp: false"))
        let out3 = try edit(paperGlobal, format: .yaml, "allowed.0", .string("gamma"))
        XCTAssertEqual(out3, paperGlobal.replacingOccurrences(of: "- alpha", with: "- gamma"))
    }

    func test_yaml_preservesQuoteStyleAndTrailingComment() throws {
        let out = try edit(paperGlobal, format: .yaml, "chunk-system.io-threads", .string("four"))
        XCTAssertEqual(out, paperGlobal.replacingOccurrences(of: "'two'", with: "'four'"))
        let out2 = try edit(paperGlobal, format: .yaml, "chunk-system.worker-threads", .int(4))
        XCTAssertEqual(out2, paperGlobal.replacingOccurrences(of: "-1 # auto", with: "4 # auto"))
        let out3 = try edit(paperGlobal, format: .yaml, "motd", .string("Bye \"now\""))
        XCTAssertEqual(out3, paperGlobal.replacingOccurrences(of: #""Hello \"there\"""#, with: #""Bye \"now\"""#))
    }

    func test_yaml_crlfAndNoTrailingNewlineSurvive() throws {
        let source = crlf(paperGlobal)
        XCTAssertEqual(YAMLParser.parse(path: "x", text: source).rawText, source)
        let out = try edit(source, format: .yaml, "worlds.1.radius", .int(6))
        XCTAssertEqual(out, source.replacingOccurrences(of: "radius: 4", with: "radius: 6"))
    }

    func test_yaml_flowCollectionsAreReadOnly() {
        let file = YAMLParser.parse(path: "x", text: paperGlobal)
        let spawn = file.entry(forDisplayKey: "spawn")
        XCTAssertEqual(spawn?.isEditable, false)
        XCTAssertEqual(spawn?.value, .array([.int(1), .int(2), .int(3)]))
        XCTAssertThrowsError(try YAMLParser.serialize(original: file, updatedValues: ["spawn": .string("x")]))
    }

    func test_yaml_unsafeStructureDegradesToRawText() {
        // Multi-line plain scalar.
        XCTAssertEqual(YAMLParser.parse(path: "x", text: "a: first\n  second\nb: 1\n").format, .unknown)
        // Tag.
        XCTAssertEqual(YAMLParser.parse(path: "x", text: "a: !!str 1\n").format, .unknown)
        // Tab indentation.
        XCTAssertEqual(YAMLParser.parse(path: "x", text: "a:\n\tb: 1\n").format, .unknown)
    }

    func test_yaml_yesNoStyleAndTypeCoercion() throws {
        let text = "pvp: yes\nnether: off\ndifficulty: 2\n"
        XCTAssertEqual(try edit(text, format: .yaml, "pvp", .bool(false)), "pvp: no\nnether: off\ndifficulty: 2\n")
        // An enum picker hands back a string for an int field.
        XCTAssertEqual(try edit(text, format: .yaml, "difficulty", .string("3")), "pvp: yes\nnether: off\ndifficulty: 3\n")
        XCTAssertThrowsError(try edit(text, format: .yaml, "difficulty", .string("hard")))
    }

    func test_yaml_stringThatLooksLikeANumberStaysAString() throws {
        let out = try edit("name: abc\n", format: .yaml, "name", .string("123"))
        XCTAssertEqual(out, "name: \"123\"\n")
    }

    // MARK: - TOML (P2)

    private let forgeServerToml = """
    #General settings
    [general] # general section
    	#Disable the thing
    	enabled = true
    	#Max count
    	maxCount = 10
    	names = ["a", "b"]
    	limits = { low = 1, high = 2 }

    ["quoted.section"]
    	enabled = false

    [client] # client section
    	#Same key name as in [general]
    	enabled = false
    	label = 'plain'
    	pattern = [
    		"x", # first
    		"y",
    	]
    	scale = 1.5 # trailing
    """

    func test_toml_commentedHeadersKeepSectionsApart() {
        for source in [forgeServerToml, crlf(forgeServerToml)] {
            let file = TOMLParser.parse(path: "mod-server.toml", text: source)
            XCTAssertEqual(file.format, .toml)
            XCTAssertEqual(value(file, "general.enabled"), .bool(true))
            XCTAssertEqual(value(file, "client.enabled"), .bool(false))
            XCTAssertEqual(value(file, "quoted.section.enabled"), .bool(false))
            XCTAssertEqual(value(file, "client.scale"), .double(1.5))
            XCTAssertEqual(Set(file.entries.map(\.displayKey)).count, file.entries.count, "no key collisions")
        }
    }

    func test_toml_editInSecondSectionChangesOnlyThatValue() throws {
        for source in [forgeServerToml, crlf(forgeServerToml)] {
            let out = try edit(source, format: .toml, "client.enabled", .bool(true))
            guard let header = source.range(of: "[client]"),
                  let target = source.range(of: "enabled = false", range: header.upperBound..<source.endIndex) else {
                return XCTFail("fixture")
            }
            var want = source
            want.replaceSubrange(target, with: "enabled = true")
            XCTAssertEqual(out, want)
        }
    }

    func test_toml_trailingCommentAndLiteralStyleKept() throws {
        let out = try edit(forgeServerToml, format: .toml, "client.scale", .double(2.5))
        XCTAssertEqual(out, forgeServerToml.replacingOccurrences(of: "scale = 1.5 # trailing", with: "scale = 2.5 # trailing"))
        let out2 = try edit(forgeServerToml, format: .toml, "client.label", .string("fancy"))
        XCTAssertEqual(out2, forgeServerToml.replacingOccurrences(of: "'plain'", with: "'fancy'"))
    }

    func test_toml_arraysAndInlineTablesAreReadOnly() {
        let file = TOMLParser.parse(path: "x.toml", text: forgeServerToml)
        XCTAssertEqual(file.entry(forDisplayKey: "general.names")?.isEditable, false)
        XCTAssertEqual(file.entry(forDisplayKey: "general.limits")?.isEditable, false)
        let multi = file.entry(forDisplayKey: "client.pattern")
        XCTAssertEqual(multi?.isEditable, false)
        XCTAssertEqual(multi?.value, .array([.string("x"), .string("y")]))
        XCTAssertThrowsError(try TOMLParser.serialize(original: file, updatedValues: ["general.names": .string("z")]))
        // Multi-line array didn't derail the keys after it.
        XCTAssertEqual(value(file, "client.scale"), .double(1.5))
    }

    // MARK: - JSON / JSON5 (P3)

    private let json5Config = """
    {
      // general options
      "general": {
        "speed": 10, // fast
        "name": "alpha",
      },
      "client": {
        "speed": 5,
        'quote': 'single',
      },
      /* block comment */
      list: [1, 2, 3],
      items: [ { "id": 1 }, { "id": 2 }, ],
      "empty": null,
    }
    """

    func test_json5_nestedEditHitsTheRightLineAndIsApplied() throws {
        let out = try edit(json5Config, format: .json5, "client.speed", .int(7))
        XCTAssertEqual(out, json5Config.replacingOccurrences(of: "\"speed\": 5,", with: "\"speed\": 7,"))
        let out2 = try edit(json5Config, format: .json5, "general.speed", .int(99))
        XCTAssertEqual(out2, json5Config.replacingOccurrences(of: "\"speed\": 10, // fast", with: "\"speed\": 99, // fast"))
    }

    func test_json5_editInsideArrayOfObjectsAndQuoteStyle() throws {
        let out = try edit(json5Config, format: .json5, "items.1.id", .int(20))
        XCTAssertEqual(out, json5Config.replacingOccurrences(of: "{ \"id\": 2 }", with: "{ \"id\": 20 }"))
        let out2 = try edit(json5Config, format: .json5, "client.quote", .string("it's"))
        XCTAssertEqual(out2, json5Config.replacingOccurrences(of: "'single'", with: #"'it\'s'"#))
    }

    func test_json5_unappliableEditsThrow() {
        let file = JSONParser.parse(path: "x.json5", text: json5Config, format: .json5)
        XCTAssertThrowsError(try ConfigEditor.apply(file: file, updatedValues: ["client.missing": .int(1)])) {
            XCTAssertEqual($0 as? ConfigEditError, .keyNotFound("client.missing"))
        }
        XCTAssertThrowsError(try ConfigEditor.apply(file: file, updatedValues: ["list": .string("x")]))
        XCTAssertThrowsError(try ConfigEditor.apply(file: file, updatedValues: ["empty": .string("x")]))
        XCTAssertEqual(file.entry(forDisplayKey: "list")?.isEditable, false)
    }

    func test_json_plainEditKeepsFormattingAndKeyOrder() throws {
        let source = "{\n    \"zeta\": 1,\n    \"alpha\": {\n        \"url\": \"http://x/y\",\n        \"on\": true\n    }\n}\n"
        let out = try edit(source, format: .json, "alpha.on", .bool(false))
        XCTAssertEqual(out, source.replacingOccurrences(of: "\"on\": true", with: "\"on\": false"))
    }

    func test_json_crlfSurvives() throws {
        let source = crlf("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
        let out = try edit(source, format: .json, "b", .int(3))
        XCTAssertEqual(out, source.replacingOccurrences(of: "\"b\": 2", with: "\"b\": 3"))
    }

    // MARK: - Cross-format guarantees

    func test_noEditIsByteIdenticalForEveryFormat() throws {
        let cases: [(ConfigFormat, String)] = [
            (.javaProperties, serverProperties),
            (.javaProperties, crlf(serverProperties) + "\r\n"),
            (.yaml, paperGlobal),
            (.yaml, crlf(paperGlobal) + "\r\n"),
            (.toml, forgeServerToml),
            (.toml, crlf(forgeServerToml)),
            (.json5, json5Config),
            (.json5, json5Config + "\n"),
        ]
        for (format, text) in cases {
            let file = ConfigEditor.parse(path: "x", text: text, format: format)
            XCTAssertEqual(try ConfigEditor.apply(file: file, updatedValues: [:]), text, "\(format)")
        }
    }

    func test_editingUnknownFormatThrows() {
        let file = ConfigEditor.parse(path: "x", text: "{ nope", format: .json)
        XCTAssertEqual(file.format, .unknown)
        XCTAssertThrowsError(try ConfigEditor.apply(file: file, updatedValues: ["a": .int(1)]))
    }

    func test_toml_arrayCommentsAndEscapedQuotes() {
        let text = "tags = [\n  \"a\\\"b\", # quote inside\n  'c#d', # hash inside a literal\n  \"e\"\n]\nnext = 2\n"
        let file = TOMLParser.parse(path: "x.toml", text: text)
        XCTAssertEqual(value(file, "tags"), .array([.string("a\"b"), .string("c#d"), .string("e")]))
        XCTAssertEqual(value(file, "next"), .int(2))
    }
}
