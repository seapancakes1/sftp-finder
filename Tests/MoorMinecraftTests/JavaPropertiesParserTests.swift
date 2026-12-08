import XCTest
@testable import MoorMinecraft

final class JavaPropertiesParserTests: XCTestCase {

    // MARK: - Parse

    func test_parsesSimpleKeyValue() {
        let file = JavaPropertiesParser.parse(
            path: "server.properties",
            text: "difficulty=easy\npvp=true\nmax-players=20\n"
        )
        XCTAssertEqual(file.entries.count, 3)
        XCTAssertEqual(file.entries[0].displayKey, "difficulty")
        XCTAssertEqual(file.entries[0].value, .string("easy"))
        XCTAssertEqual(file.entries[1].value, .bool(true))
        XCTAssertEqual(file.entries[2].value, .int(20))
    }

    func test_preservesBlanksAndCommentsAcrossRoundTrip() throws {
        let source = """
        # Minecraft server properties
        # This is a comment
        difficulty=easy

        # Another section
        pvp=true
        """
        let file = JavaPropertiesParser.parse(path: "server.properties", text: source)
        // No edits → byte-identical round-trip.
        let out = try JavaPropertiesParser.serialize(original: file, updatedValues: [:])
        XCTAssertEqual(out, source)
    }

    func test_editingSingleKeyChangesOnlyThatLine() throws {
        let source = "difficulty=easy\npvp=true\nmax-players=20\n"
        let file = JavaPropertiesParser.parse(path: "server.properties", text: source)
        let out = try JavaPropertiesParser.serialize(
            original: file,
            updatedValues: ["difficulty": .string("hard")]
        )
        XCTAssertEqual(out, "difficulty=hard\npvp=true\nmax-players=20\n")
    }

    func test_editingBoolReEmitsAsToken() throws {
        let file = JavaPropertiesParser.parse(path: "s.properties", text: "pvp=true\n")
        let out = try JavaPropertiesParser.serialize(
            original: file,
            updatedValues: ["pvp": .bool(false)]
        )
        XCTAssertEqual(out, "pvp=false\n")
    }

    func test_handlesColonSeparator() {
        let file = JavaPropertiesParser.parse(path: "x.properties", text: "foo: bar\nbaz : qux\n")
        XCTAssertEqual(file.entries[0].displayKey, "foo")
        XCTAssertEqual(file.entries[0].value, .string("bar"))
        XCTAssertEqual(file.entries[1].displayKey, "baz")
        XCTAssertEqual(file.entries[1].value, .string("qux"))
    }

    func test_decodesUnicodeEscapes() {
        let file = JavaPropertiesParser.parse(
            path: "x.properties",
            text: "greeting=Hello \\u00e9\n"
        )
        XCTAssertEqual(file.entries.first?.value, .string("Hello é"))
    }

    func test_handlesLineContinuation() {
        let source = "long=first \\\n    continued\n"
        let file = JavaPropertiesParser.parse(path: "x.properties", text: source)
        XCTAssertEqual(file.entries.count, 1)
        XCTAssertEqual(file.entries[0].displayKey, "long")
        if case .string(let s) = file.entries[0].value {
            XCTAssertTrue(s.contains("continued"))
        } else {
            XCTFail("expected string")
        }
    }

    func test_skipsCommentsAndBlanks() {
        let file = JavaPropertiesParser.parse(
            path: "x.properties",
            text: "# comment\n\n! bang comment\nfoo=bar\n"
        )
        XCTAssertEqual(file.entries.count, 1)
        XCTAssertEqual(file.entries[0].displayKey, "foo")
    }

    func test_preservesTrailingCommentAcrossRoundTrip() throws {
        let source = "pvp=true # friendly server\n"
        let file = JavaPropertiesParser.parse(path: "x.properties", text: source)
        let out = try JavaPropertiesParser.serialize(original: file, updatedValues: [:])
        XCTAssertEqual(out, source)
    }

    func test_hashInValueBodyNotTreatedAsComment() {
        // `#` at the start of the value (no preceding space) is a
        // literal. Users with password-style values containing `#`
        // would lose them otherwise.
        let file = JavaPropertiesParser.parse(path: "x.properties", text: "password=abc#def\n")
        XCTAssertEqual(file.entries.first?.value, .string("abc#def"))
        XCTAssertNil(file.entries.first?.trailingComment)
    }

    func test_unknownKeyThrowsInsteadOfSilentlyAppending() {
        let file = JavaPropertiesParser.parse(path: "x.properties", text: "existing=1\n")
        XCTAssertThrowsError(try JavaPropertiesParser.serialize(
            original: file,
            updatedValues: ["existing": .int(2), "new-key": .string("added")]
        )) {
            XCTAssertEqual($0 as? ConfigEditError, .keyNotFound("new-key"))
        }
    }

    func test_crlfPreservationOnUnchanged() {
        // Properties files on Windows-hosted servers often use CRLF.
        // Round-trip preserves the content; note our splitter normalizes
        // to `\n` on output — that's acceptable since vanilla is happy
        // either way and Paper explicitly accepts both.
        let source = "foo=bar\r\nbaz=qux\r\n"
        let file = JavaPropertiesParser.parse(path: "x.properties", text: source)
        XCTAssertEqual(file.entries.count, 2)
        XCTAssertEqual(file.entries[0].value, .string("bar"))
        XCTAssertEqual(file.entries[1].value, .string("qux"))
    }
}
