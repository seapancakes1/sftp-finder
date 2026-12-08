import XCTest
@testable import MoorMinecraft

final class TOMLParserTests: XCTestCase {

    func test_flatScalars() {
        let file = TOMLParser.parse(
            path: "config.toml",
            text: """
            enabled = true
            radius = 16
            scale = 1.5
            name = "my server"
            """
        )
        let map = Dictionary(uniqueKeysWithValues: file.entries.map { ($0.displayKey, $0.value) })
        XCTAssertEqual(map["enabled"], .bool(true))
        XCTAssertEqual(map["radius"], .int(16))
        XCTAssertEqual(map["scale"], .double(1.5))
        XCTAssertEqual(map["name"], .string("my server"))
    }

    func test_singleLevelTable() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: """
            [graphics]
            fancy = true
            fps = 120
            """
        )
        let keys = file.entries.map(\.displayKey)
        XCTAssertEqual(Set(keys), ["graphics.fancy", "graphics.fps"])
    }

    func test_nestedTableViaDottedHeader() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: """
            [general.debug]
            verbose = true
            """
        )
        XCTAssertEqual(file.entries.first?.displayKey, "general.debug.verbose")
        XCTAssertEqual(file.entries.first?.value, .bool(true))
    }

    func test_arraysOfPrimitives() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: "dimensions = [ \"minecraft:overworld\", \"minecraft:the_nether\" ]"
        )
        if case .array(let items) = file.entries.first?.value {
            XCTAssertEqual(items.count, 2)
            XCTAssertEqual(items[0], .string("minecraft:overworld"))
        } else {
            XCTFail("expected array value")
        }
    }

    func test_intUnderscoreSeparators() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: "big = 1_000_000"
        )
        XCTAssertEqual(file.entries.first?.value, .int(1_000_000))
    }

    func test_literalStringNoEscape() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: #"path = 'C:\Users\mc'"#
        )
        XCTAssertEqual(file.entries.first?.value, .string("C:\\Users\\mc"))
    }

    func test_commentsAndBlanksPreservedAcrossRoundTrip() throws {
        let source = """
        # Top-level comment
        enabled = true

        [section]
        # Section comment
        radius = 8
        """
        let file = TOMLParser.parse(path: "c.toml", text: source)
        let out = try TOMLParser.serialize(original: file, updatedValues: [:])
        XCTAssertEqual(out, source)
    }

    func test_editSingleKeyChangesOnlyThatLine() throws {
        let source = """
        # A comment
        enabled = true
        radius = 8
        """
        let file = TOMLParser.parse(path: "c.toml", text: source)
        let out = try TOMLParser.serialize(
            original: file,
            updatedValues: ["enabled": .bool(false)]
        )
        XCTAssertEqual(out, """
        # A comment
        enabled = false
        radius = 8
        """)
    }

    func test_editInSectionPreservesHeader() throws {
        let source = """
        [graphics]
        fancy = true
        fps = 120
        """
        let file = TOMLParser.parse(path: "c.toml", text: source)
        let out = try TOMLParser.serialize(
            original: file,
            updatedValues: ["graphics.fps": .int(144)]
        )
        XCTAssertTrue(out.contains("[graphics]"))
        XCTAssertTrue(out.contains("fps = 144"))
        XCTAssertTrue(out.contains("fancy = true"))
    }

    func test_preservesTrailingComment() throws {
        let source = "radius = 8  # in chunks\n"
        let file = TOMLParser.parse(path: "c.toml", text: source)
        let out = try TOMLParser.serialize(
            original: file,
            updatedValues: ["radius": .int(16)]
        )
        XCTAssertTrue(out.contains("radius = 16"))
        XCTAssertTrue(out.contains("# in chunks"))
    }

    func test_arrayOfTablesDegradesToUnknown() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: """
            [[entries]]
            id = "a"
            [[entries]]
            id = "b"
            """
        )
        XCTAssertEqual(file.format, .unknown)
        XCTAssertTrue(file.entries.isEmpty)
    }

    func test_multilineStringDegradesToUnknown() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: """
            text = \"\"\"
            hello
            world
            \"\"\"
            """
        )
        XCTAssertEqual(file.format, .unknown)
    }

    func test_datetimeDegradesToUnknown() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: "created = 2024-01-15T08:30:00Z"
        )
        XCTAssertEqual(file.format, .unknown)
    }

    func test_unknownKeyThrowsInsteadOfSilentlyAppending() {
        let file = TOMLParser.parse(path: "c.toml", text: "enabled = true\n")
        XCTAssertThrowsError(try TOMLParser.serialize(original: file, updatedValues: ["new_key": .int(42)])) {
            XCTAssertEqual($0 as? ConfigEditError, .keyNotFound("new_key"))
        }
    }

    func test_hashInsideStringNotTreatedAsComment() {
        let file = TOMLParser.parse(
            path: "c.toml",
            text: #"token = "abc#def""#
        )
        XCTAssertEqual(file.entries.first?.value, .string("abc#def"))
        XCTAssertNil(file.entries.first?.trailingComment)
    }
}
