import XCTest
@testable import MoorCore

final class SQLiteDatabaseTests: XCTestCase {
    private func makeDB() throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: nil)
        try db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, i INTEGER, d REAL, s TEXT, b BLOB)")
        return db
    }

    func testTypedBindAndColumnRoundTrip() throws {
        let db = try makeDB()
        let blob = Data([0, 1, 2, 255])
        try db.run("INSERT INTO t(i, d, s, b) VALUES(?, ?, ?, ?)",
                   [.int(Int64.max), .double(1.5), .text("héllo ☃"), .blob(blob)])
        try db.run("INSERT INTO t(i, d, s, b) VALUES(?, ?, ?, ?)", [nil, nil, nil, nil])
        try db.run("INSERT INTO t(i, d, s, b) VALUES(?, ?, ?, ?)", [0, 0.0, "", .blob(Data())])

        let rows = try db.rows("SELECT i, d, s, b FROM t ORDER BY id") { s in
            (s.optionalInt64(0), s.optionalDouble(1), s.text(2), s.blob(3))
        }
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].0, Int64.max)
        XCTAssertEqual(rows[0].1, 1.5)
        XCTAssertEqual(rows[0].2, "héllo ☃")
        XCTAssertEqual(rows[0].3, blob)
        XCTAssertNil(rows[1].0)
        XCTAssertNil(rows[1].1)
        XCTAssertNil(rows[1].2)
        XCTAssertNil(rows[1].3)
        XCTAssertEqual(rows[2].2, "")
        XCTAssertEqual(rows[2].3, Data())
    }

    func testOptionalHelpers() {
        XCTAssertEqual(SQLiteValue.int(nil as Int64?), .null)
        XCTAssertEqual(SQLiteValue.int(5 as Int64?), .int(5))
        XCTAssertEqual(SQLiteValue.text(nil as String?), .null)
        XCTAssertEqual(SQLiteValue.double(nil as Double?), .null)
    }

    func testPreparedStatementManualUse() throws {
        let db = try makeDB()
        let insert = try db.prepare("INSERT INTO t(i) VALUES(?)")
        for n in 1...3 {
            try insert.bind(1, Int64(n))
            try insert.step()
            insert.reset()
        }
        XCTAssertEqual(try db.scalarInt64("SELECT SUM(i) FROM t"), 6)
        XCTAssertEqual(db.lastInsertRowID, 3)
    }

    func testSyntaxErrorThrowsSQLiteError() throws {
        let db = try makeDB()
        XCTAssertThrowsError(try db.execute("NOT SQL")) { error in
            guard let sqlite = error as? SQLiteError else { return XCTFail("wrong error \(error)") }
            XCTAssertFalse(sqlite.message.isEmpty)
            XCTAssertNotEqual(sqlite.code, 0)
        }
    }

    func testConstraintViolationThrows() throws {
        let db = try makeDB()
        try db.run("INSERT INTO t(id) VALUES(1)")
        XCTAssertThrowsError(try db.run("INSERT INTO t(id) VALUES(1)")) { error in
            XCTAssertTrue(error is SQLiteError)
        }
        // The cached statement must still work after the failure.
        try db.run("INSERT INTO t(id) VALUES(2)")
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 2)
    }

    func testTransactionCommits() throws {
        let db = try makeDB()
        try db.transaction {
            try db.run("INSERT INTO t(i) VALUES(1)")
            try db.run("INSERT INTO t(i) VALUES(2)")
        }
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 2)
    }

    private struct Boom: Error {}

    func testTransactionRollsBackOnThrow() throws {
        let db = try makeDB()
        try db.run("INSERT INTO t(i) VALUES(0)")
        XCTAssertThrowsError(try db.transaction {
            try db.run("INSERT INTO t(i) VALUES(1)")
            throw Boom()
        }) { XCTAssertTrue($0 is Boom) }
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 1)
        // And a new transaction works afterwards.
        try db.transaction { try db.run("INSERT INTO t(i) VALUES(2)") }
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 2)
    }

    func testTransactionRollsBackOnSQLError() throws {
        let db = try makeDB()
        XCTAssertThrowsError(try db.transaction {
            try db.run("INSERT INTO t(id) VALUES(1)")
            try db.run("INSERT INTO t(id) VALUES(1)")
        })
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 0)
    }

    func testNestedTransactionInnerFailureRollsBackOnlyInner() throws {
        let db = try makeDB()
        try db.transaction {
            try db.run("INSERT INTO t(i) VALUES(1)")
            do {
                try db.transaction {
                    try db.run("INSERT INTO t(i) VALUES(2)")
                    throw Boom()
                }
            } catch {}
            try db.run("INSERT INTO t(i) VALUES(3)")
        }
        let values = try db.rows("SELECT i FROM t ORDER BY i") { $0.int64(0) }
        XCTAssertEqual(values, [1, 3])
    }

    func testNestedTransactionOuterFailureRollsBackAll() throws {
        let db = try makeDB()
        XCTAssertThrowsError(try db.transaction {
            try db.transaction { try db.run("INSERT INTO t(i) VALUES(1)") }
            throw Boom()
        })
        XCTAssertEqual(try db.scalarInt64("SELECT COUNT(*) FROM t"), 0)
    }

    func testUserVersion() throws {
        let db = try SQLiteDatabase(path: nil)
        XCTAssertEqual(try db.userVersion, 0)
        try db.setUserVersion(7)
        XCTAssertEqual(try db.userVersion, 7)
    }

    func testForeignKeysEnabled() throws {
        let db = try SQLiteDatabase(path: nil)
        XCTAssertEqual(try db.scalarInt64("PRAGMA foreign_keys"), 1)
        try db.execute("CREATE TABLE p(id INTEGER PRIMARY KEY); CREATE TABLE c(p INTEGER REFERENCES p(id))")
        XCTAssertThrowsError(try db.run("INSERT INTO c(p) VALUES(99)"))
    }

    func testFileDatabaseUsesWALAndPersists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-sqlite-\(UUID().uuidString).db")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path + suffix)
            }
        }
        do {
            let db = try SQLiteDatabase(path: url.path)
            XCTAssertEqual(try db.scalarText("PRAGMA journal_mode"), "wal")
            try db.execute("CREATE TABLE t(x)")
            try db.run("INSERT INTO t(x) VALUES(?)", ["persisted"])
        }
        let reopened = try SQLiteDatabase(path: url.path)
        XCTAssertEqual(try reopened.scalarText("SELECT x FROM t"), "persisted")
    }

    func testOpeningGarbageFileThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moor-garbage-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0x41, count: 4096).write(to: url)
        XCTAssertThrowsError(try SQLiteDatabase(path: url.path))
    }

    func testFinalizedStatementThrowsInsteadOfCrashing() throws {
        let db = try makeDB()
        let statement = try db.prepare("SELECT 1")
        statement.finalize()
        XCTAssertThrowsError(try statement.step())
        XCTAssertThrowsError(try statement.bind(1, Int64(1)))
    }
}
