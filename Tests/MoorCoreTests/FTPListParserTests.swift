import XCTest
@testable import MoorCore

final class FTPListParserTests: XCTestCase {
    func testParsesFileWithTimeOfDay() {
        let raw = "-rw-r--r--  1 alice users    1234 Apr 22 14:33 report.pdf"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/home/alice")
        XCTAssertEqual(files.count, 1)
        let f = files[0]
        XCTAssertEqual(f.name, "report.pdf")
        XCTAssertEqual(f.path, "/home/alice/report.pdf")
        XCTAssertEqual(f.size, 1234)
        XCTAssertFalse(f.isDirectory)
        XCTAssertNotNil(f.modifiedAt)
        XCTAssertEqual(f.permissions, 0o644)
    }

    func testParsesDirectoryEntry() {
        let raw = "drwxr-xr-x  2 bob  staff   4096 Mar  5  2025 archive"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "archive")
        XCTAssertTrue(files[0].isDirectory)
        XCTAssertEqual(files[0].permissions, 0o755)
    }

    func testParsesOldFileWithYear() {
        let raw = "-rw-r--r--  1 root root    512 Jan  3  2023 backup.tar"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/var")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "backup.tar")
        XCTAssertEqual(files[0].size, 512)
        let comps = Calendar(identifier: .gregorian).dateComponents([.year], from: files[0].modifiedAt!)
        XCTAssertEqual(comps.year, 2023)
    }

    func testSkipsTotalHeader() {
        let raw = """
        total 4
        -rw-r--r--  1 u g 100 Apr 22 14:33 a.txt
        """
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "a.txt")
    }

    func testSkipsDotAndDoubleDot() {
        let raw = """
        drwxr-xr-x  2 u g 4096 Apr 22 14:33 .
        drwxr-xr-x  2 u g 4096 Apr 22 14:33 ..
        -rw-r--r--  1 u g  100 Apr 22 14:33 real.txt
        """
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "real.txt")
    }

    func testSymlinkTargetIsStripped() {
        let raw = "lrwxrwxrwx  1 u g 12 Apr 22 14:33 current -> /opt/v2.3"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/srv")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "current")
        XCTAssertFalse(files[0].isDirectory)
    }

    func testFilenameWithSpaces() {
        let raw = "-rw-r--r--  1 u g 42 Apr 22 14:33 My Report 2026.pdf"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "My Report 2026.pdf")
    }

    func testSkipsMalformedLines() {
        let raw = """
        garbage line
        -rw-r--r--  1 u g 10 Apr 22 14:33 valid.txt
        also bad
        """
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "valid.txt")
    }

    func testEmptyInput() {
        XCTAssertTrue(FTPListParser.parseUnixListing("", parentPath: "/").isEmpty)
        XCTAssertTrue(FTPListParser.parseUnixListing("\n\r\n", parentPath: "/").isEmpty)
    }

    func testRootPathNoDoubleSlash() {
        let raw = "-rw-r--r--  1 u g 10 Apr 22 14:33 file.txt"
        let files = FTPListParser.parseUnixListing(raw, parentPath: "/")
        XCTAssertEqual(files[0].path, "/file.txt")
    }

    func testSymlinkLineGivesNameAndTarget() {
        let link = FTPListParser.symlink(inLine: "lrwxrwxrwx   1 ftp ftp           12 Dec 08 12:00 my notes.txt -> ../real/notes.txt")
        XCTAssertEqual(link?.name, "my notes.txt")
        XCTAssertEqual(link?.target, "../real/notes.txt")
        XCTAssertNil(FTPListParser.symlink(inLine: "-rw-r--r--   1 ftp ftp           12 Dec 08 12:00 a -> b"))
        XCTAssertNil(FTPListParser.symlink(inLine: "lrwxrwxrwx   1 ftp ftp           12 Dec 08 12:00 no-arrow"))
    }
}
