import XCTest
@testable import MoorMinecraft

final class JSONParserTests: XCTestCase {

    func test_flatObjectParses() {
        let file = JSONParser.parse(
            path: "opts.json",
            text: #"{"difficulty": "easy", "pvp": true, "max-players": 20}"#,
            format: .json
        )
        let map = Dictionary(uniqueKeysWithValues: file.entries.map { ($0.displayKey, $0.value) })
        XCTAssertEqual(map["difficulty"], .string("easy"))
        XCTAssertEqual(map["pvp"], .bool(true))
        XCTAssertEqual(map["max-players"], .int(20))
    }

    func test_nestedObjectFlattensDotted() {
        let file = JSONParser.parse(
            path: "cfg.json",
            text: #"{"graphics": {"fancy": true, "fps": 120}}"#,
            format: .json
        )
        let keys = Set(file.entries.map(\.displayKey))
        XCTAssertTrue(keys.contains("graphics.fancy"))
        XCTAssertTrue(keys.contains("graphics.fps"))
    }

    func test_json5StripsLineComments() {
        let source = """
        {
          // first option
          "a": 1,
          "b": 2 // trailing comment
        }
        """
        let file = JSONParser.parse(path: "cfg.json5", text: source, format: .json5)
        let map = Dictionary(uniqueKeysWithValues: file.entries.map { ($0.displayKey, $0.value) })
        XCTAssertEqual(map["a"], .int(1))
        XCTAssertEqual(map["b"], .int(2))
    }

    func test_json5StripsTrailingCommas() {
        let file = JSONParser.parse(
            path: "cfg.json5",
            text: "{\"a\": 1, \"b\": 2,}",
            format: .json5
        )
        XCTAssertEqual(file.entries.count, 2)
    }

    func test_json5BlockCommentStripped() {
        let source = "{ /* block */ \"a\": 1 }"
        let file = JSONParser.parse(path: "cfg.json5", text: source, format: .json5)
        XCTAssertEqual(file.entries.first?.value, .int(1))
    }

    func test_json5EditPreservesComments() throws {
        let source = """
        {
          // the knob
          "speed": 10,
          "verbose": false
        }
        """
        let file = JSONParser.parse(path: "cfg.json5", text: source, format: .json5)
        let out = try JSONParser.serialize(original: file, updatedValues: ["speed": .int(20)])
        XCTAssertTrue(out.contains("// the knob"),
                      "expected line comment preserved, got:\n\(out)")
        XCTAssertTrue(out.contains("\"speed\": 20"),
                      "expected updated value, got:\n\(out)")
        XCTAssertTrue(out.contains("\"verbose\": false"),
                      "expected untouched key, got:\n\(out)")
    }

    func test_plainJSONRoundTripOnNoEdits() throws {
        // No edits = byte-identical rawText return.
        let source = #"{"a": 1}"#
        let file = JSONParser.parse(path: "c.json", text: source, format: .json)
        let out = try JSONParser.serialize(original: file, updatedValues: [:])
        XCTAssertEqual(out, source)
    }

    func test_invalidJSONDegradesToUnknown() {
        let file = JSONParser.parse(
            path: "c.json",
            text: "{ this is not json",
            format: .json
        )
        XCTAssertEqual(file.format, .unknown)
        XCTAssertTrue(file.entries.isEmpty)
        XCTAssertFalse(file.parseWarnings.isEmpty)
    }
}
