import XCTest
@testable import MoorMinecraft

final class RunScriptParserTests: XCTestCase {

    // MARK: - NeoForge

    func test_parseNeoForge_21_1() {
        let text = """
        #!/usr/bin/env sh
        java @user_jvm_args.txt @libraries/net/neoforged/neoforge/21.1.95/unix_args.txt "$@"
        """
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .neoforge)
        XCTAssertEqual(parsed?.minecraftVersion, "1.21.1")
        XCTAssertEqual(parsed?.loaderVersion, "21.1.95")
    }

    func test_parseNeoForge_20_4() {
        let text = "java @libraries/net/neoforged/neoforge/20.4.237/unix_args.txt \"$@\""
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .neoforge)
        XCTAssertEqual(parsed?.minecraftVersion, "1.20.4")
        XCTAssertEqual(parsed?.loaderVersion, "20.4.237")
    }

    func test_parseNeoForge_majorOnlyMC() {
        // 21.0.x maps to the base 1.21 release (no patch suffix).
        let text = "java @libraries/net/neoforged/neoforge/21.0.143/unix_args.txt"
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.minecraftVersion, "1.21")
        XCTAssertEqual(parsed?.loaderVersion, "21.0.143")
    }

    func test_parseNeoForge_betaSuffix() {
        let text = "java @libraries/net/neoforged/neoforge/21.1.0-beta/unix_args.txt"
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .neoforge)
        XCTAssertEqual(parsed?.minecraftVersion, "1.21.1")
        XCTAssertEqual(parsed?.loaderVersion, "21.1.0")
    }

    func test_parseNeoForge_windowsBatch() {
        // run.bat variant uses backslashes in some templates but the
        // args-file path remains forward-slashed. The parser looks at the
        // library path only, so either works.
        let text = """
        @echo off
        java @user_jvm_args.txt @libraries/net/neoforged/neoforge/21.1.95/win_args.txt %*
        """
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .neoforge)
        XCTAssertEqual(parsed?.loaderVersion, "21.1.95")
    }

    // MARK: - Forge

    func test_parseForge_1_20_1() {
        let text = """
        java @user_jvm_args.txt @libraries/net/minecraftforge/forge/1.20.1-47.3.22/unix_args.txt "$@"
        """
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .forge)
        XCTAssertEqual(parsed?.minecraftVersion, "1.20.1")
        XCTAssertEqual(parsed?.loaderVersion, "47.3.22")
    }

    func test_parseForge_shortMCVersion() {
        // Some Forge folder names drop the patch on the MC version (e.g.
        // `1.20-46.0.14`). The MC group captures with or without patch.
        let text = "java @libraries/net/minecraftforge/forge/1.20-46.0.14/unix_args.txt"
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .forge)
        XCTAssertEqual(parsed?.minecraftVersion, "1.20")
        XCTAssertEqual(parsed?.loaderVersion, "46.0.14")
    }

    // MARK: - Negative / edge cases

    func test_parseUnrelatedScript_returnsNil() {
        let text = "java -Xmx4G -jar paper.jar nogui"
        XCTAssertNil(RunScriptParser.parse(text))
    }

    func test_parseEmpty_returnsNil() {
        XCTAssertNil(RunScriptParser.parse(""))
    }

    func test_parseFirstMatchWins() {
        // When both NeoForge and Forge paths appear, NeoForge wins
        // because it's checked first (reflects modern default).
        let text = """
        @libraries/net/neoforged/neoforge/21.1.95/unix_args.txt
        @libraries/net/minecraftforge/forge/1.20.1-47.3.22/unix_args.txt
        """
        let parsed = RunScriptParser.parse(text)
        XCTAssertEqual(parsed?.engine, .neoforge)
    }
}
