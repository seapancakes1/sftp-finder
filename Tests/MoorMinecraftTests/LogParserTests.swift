import XCTest
@testable import MoorMinecraft

final class LogParserTests: XCTestCase {

    func test_parsesVanillaInfoLine() {
        let line = LogParser.parseLine("[21:42:15] [Server thread/INFO]: Done (2.458s)!")
        XCTAssertEqual(line.timestamp, "21:42:15")
        XCTAssertEqual(line.thread, "Server thread")
        XCTAssertEqual(line.level, .info)
        XCTAssertEqual(line.message, "Done (2.458s)!")
    }

    func test_parsesWarn() {
        let line = LogParser.parseLine("[12:00:00] [main/WARN]: config missing")
        XCTAssertEqual(line.level, .warn)
    }

    func test_parsesError() {
        let line = LogParser.parseLine("[12:00:01] [Server thread/ERROR]: Kaboom")
        XCTAssertEqual(line.level, .error)
    }

    func test_parsesDebug() {
        let line = LogParser.parseLine("[12:00:02] [main/DEBUG]: verbose")
        XCTAssertEqual(line.level, .debug)
    }

    func test_parsesFatal() {
        let line = LogParser.parseLine("[12:00:03] [DedicatedServer/FATAL]: unrecoverable")
        XCTAssertEqual(line.level, .fatal)
    }

    func test_continuationLineHasNoLevel() {
        let line = LogParser.parseLine("\tat java.base/java.lang.Thread.run(Thread.java:840)")
        XCTAssertNil(line.level)
        XCTAssertNil(line.timestamp)
        XCTAssertTrue(line.isContinuation)
        XCTAssertEqual(line.message, "\tat java.base/java.lang.Thread.run(Thread.java:840)")
    }

    func test_messageWithBracketsNotReparsed() {
        // Body contains `[Mod]` — must NOT be interpreted as a second
        // prefix. The message should preserve the brackets as-is.
        let line = LogParser.parseLine("[12:00:04] [main/INFO]: Loaded [Sodium] mod")
        XCTAssertEqual(line.level, .info)
        XCTAssertEqual(line.message, "Loaded [Sodium] mod")
    }

    func test_threadNameWithSlash() {
        // Forge sometimes prints `Server thread/INFO/FabricLoader` —
        // last `/` is the level separator.
        let line = LogParser.parseLine("[12:00:05] [Server thread/FabricLoader/INFO]: loaded")
        XCTAssertEqual(line.level, .info)
        XCTAssertEqual(line.thread, "Server thread/FabricLoader")
    }

    func test_unknownLevelFallsThroughToContinuation() {
        // `VERBOSE` isn't a Log4j level — treat the line as a
        // continuation rather than misclassifying.
        let line = LogParser.parseLine("[12:00:06] [main/VERBOSE]: nope")
        // The prefix parses but no level matches; we surface a
        // thread but no level (still not a full continuation since
        // there IS a timestamp). UI renders it similarly to info.
        XCTAssertEqual(line.timestamp, "12:00:06")
        XCTAssertEqual(line.thread, "main")
        XCTAssertNil(line.level)
    }

    func test_parseWholeFilePreservesOrder() {
        let text = """
        [12:00:00] [main/INFO]: start
        [12:00:01] [main/WARN]: hmm
        \tat something.java:1
        [12:00:02] [main/INFO]: done
        """
        let lines = LogParser.parse(text)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0].level, .info)
        XCTAssertEqual(lines[1].level, .warn)
        XCTAssertTrue(lines[2].isContinuation)
        XCTAssertEqual(lines[3].level, .info)
    }

    func test_crlfLineEndingsStripped() {
        let text = "[12:00:00] [main/INFO]: hello\r\n[12:00:01] [main/WARN]: world\r\n"
        let lines = LogParser.parse(text)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].message, "hello")
        XCTAssertEqual(lines[1].message, "world")
    }

    func test_severityOrdering() {
        XCTAssertLessThan(LogLine.Level.info.severity, LogLine.Level.warn.severity)
        XCTAssertLessThan(LogLine.Level.warn.severity, LogLine.Level.error.severity)
        XCTAssertLessThan(LogLine.Level.error.severity, LogLine.Level.fatal.severity)
    }
}
