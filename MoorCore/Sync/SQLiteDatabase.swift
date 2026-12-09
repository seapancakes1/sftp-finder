import Foundation
import SQLite3

/// An error reported by SQLite: the (extended) result code plus its message.
public struct SQLiteError: Error, Equatable, CustomStringConvertible {
    public let code: Int32
    public let message: String

    public init(code: Int32, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "SQLite error \(code): \(message)" }
}

/// A value that can be bound to a statement parameter.
public enum SQLiteValue: Equatable, Sendable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    public static func int(_ value: Int64?) -> SQLiteValue {
        value.map { .int($0) } ?? .null
    }

    public static func double(_ value: Double?) -> SQLiteValue {
        value.map { .double($0) } ?? .null
    }

    public static func text(_ value: String?) -> SQLiteValue {
        value.map { .text($0) } ?? .null
    }
}

extension SQLiteValue: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral,
                       ExpressibleByFloatLiteral, ExpressibleByNilLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(stringLiteral value: String) { self = .text(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(nilLiteral: ()) { self = .null }
}

private enum SQLiteConstants {
    /// `SQLITE_TRANSIENT` is a macro (`(sqlite3_destructor_type)-1`) that Swift can't import.
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}

/// A prepared statement. Parameter indexes are 1-based (as in SQLite),
/// column indexes are 0-based.
///
/// A statement must not be used after the `SQLiteDatabase` that created it
/// is deallocated. Not thread-safe.
public final class SQLiteStatement {
    private var stmt: OpaquePointer?

    fileprivate init(db: OpaquePointer, sql: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &handle, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = String(cString: sqlite3_errmsg(db))
            if let handle { sqlite3_finalize(handle) }
            throw SQLiteError(code: rc, message: message)
        }
        stmt = handle
    }

    deinit { finalize() }

    /// Releases the statement early. Safe to call more than once.
    public func finalize() {
        if let stmt { sqlite3_finalize(stmt) }
        stmt = nil
    }

    // MARK: Binding

    public func bind(_ index: Int32, _ value: Int64) throws {
        try check(sqlite3_bind_int64(try handle(), index, value))
    }

    public func bind(_ index: Int32, _ value: Double) throws {
        try check(sqlite3_bind_double(try handle(), index, value))
    }

    public func bind(_ index: Int32, _ value: String) throws {
        try check(sqlite3_bind_text(try handle(), index, value, -1, SQLiteConstants.transient))
    }

    public func bind(_ index: Int32, _ value: Data) throws {
        let stmt = try handle()
        let rc: Int32 = value.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else {
                return sqlite3_bind_zeroblob(stmt, index, 0)
            }
            return sqlite3_bind_blob(stmt, index, base, Int32(raw.count), SQLiteConstants.transient)
        }
        try check(rc)
    }

    public func bindNull(_ index: Int32) throws {
        try check(sqlite3_bind_null(try handle(), index))
    }

    public func bind(_ index: Int32, _ value: SQLiteValue) throws {
        switch value {
        case .null: try bindNull(index)
        case .int(let v): try bind(index, v)
        case .double(let v): try bind(index, v)
        case .text(let v): try bind(index, v)
        case .blob(let v): try bind(index, v)
        }
    }

    /// Binds `values` to parameters 1...n.
    public func bind(_ values: [SQLiteValue]) throws {
        for (offset, value) in values.enumerated() {
            try bind(Int32(offset + 1), value)
        }
    }

    // MARK: Stepping

    /// Advances the statement. Returns true if a row is available, false when done.
    @discardableResult
    public func step() throws -> Bool {
        let rc = sqlite3_step(try handle())
        switch rc {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw error(rc)
        }
    }

    /// Resets for re-execution and clears all bindings.
    public func reset() {
        guard let stmt else { return }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
    }

    // MARK: Columns

    public func isNull(_ column: Int32) -> Bool {
        guard let stmt else { return true }
        return sqlite3_column_type(stmt, column) == SQLITE_NULL
    }

    public func int64(_ column: Int32) -> Int64 {
        guard let stmt else { return 0 }
        return sqlite3_column_int64(stmt, column)
    }

    public func double(_ column: Int32) -> Double {
        guard let stmt else { return 0 }
        return sqlite3_column_double(stmt, column)
    }

    /// nil when the column is NULL.
    public func text(_ column: Int32) -> String? {
        guard let stmt, sqlite3_column_type(stmt, column) != SQLITE_NULL,
              let cString = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: cString)
    }

    /// nil when the column is NULL.
    public func blob(_ column: Int32) -> Data? {
        guard let stmt, sqlite3_column_type(stmt, column) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    public func optionalInt64(_ column: Int32) -> Int64? {
        isNull(column) ? nil : int64(column)
    }

    public func optionalDouble(_ column: Int32) -> Double? {
        isNull(column) ? nil : double(column)
    }

    // MARK: Helpers

    private func handle() throws -> OpaquePointer {
        guard let stmt else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "statement is finalized")
        }
        return stmt
    }

    private func check(_ rc: Int32) throws {
        if rc != SQLITE_OK { throw error(rc) }
    }

    private func error(_ rc: Int32) -> SQLiteError {
        var message = "unknown error"
        if let stmt, let db = sqlite3_db_handle(stmt) {
            message = String(cString: sqlite3_errmsg(db))
        }
        return SQLiteError(code: rc, message: message)
    }
}

/// A minimal wrapper over a SQLite connection. Not thread-safe: the owner
/// must serialize access.
public final class SQLiteDatabase {
    private var handle: OpaquePointer?
    private var statementCache: [String: SQLiteStatement] = [:]
    private var transactionDepth = 0

    /// Opens (creating if needed) the database at `path`, or an in-memory
    /// database when `path` is nil. Enables WAL, foreign keys and a busy timeout.
    public init(path: String?) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path ?? ":memory:", &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            var message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            if let db {
                let osError = sqlite3_system_errno(db)
                if osError != 0 { message += " (errno \(osError): \(String(cString: strerror(osError))))" }
                sqlite3_close_v2(db)
            }
            throw SQLiteError(code: rc, message: message)
        }
        handle = db
        sqlite3_busy_timeout(db, 5_000)
        do {
            // journal_mode returns a row, so it can't go through `execute`.
            _ = try rows("PRAGMA journal_mode=WAL") { $0.text(0) }
            try execute("PRAGMA foreign_keys=ON")
            try execute("PRAGMA synchronous=NORMAL")
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    private func close() {
        statementCache.values.forEach { $0.finalize() }
        statementCache.removeAll()
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private func openHandle() throws -> OpaquePointer {
        guard let handle else {
            throw SQLiteError(code: SQLITE_MISUSE, message: "database is closed")
        }
        return handle
    }

    private func lastError(_ rc: Int32) -> SQLiteError {
        let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "database is closed"
        return SQLiteError(code: rc, message: message)
    }

    // MARK: Execution

    /// Runs one or more statements that return no rows.
    public func execute(_ sql: String) throws {
        let rc = sqlite3_exec(try openHandle(), sql, nil, nil, nil)
        if rc != SQLITE_OK { throw lastError(rc) }
    }

    /// Prepares an uncached statement owned by the caller.
    public func prepare(_ sql: String) throws -> SQLiteStatement {
        try SQLiteStatement(db: try openHandle(), sql: sql)
    }

    private func cachedStatement(_ sql: String) throws -> SQLiteStatement {
        if let existing = statementCache[sql] { return existing }
        let statement = try prepare(sql)
        statementCache[sql] = statement
        return statement
    }

    /// Runs a statement with bound parameters, discarding any rows.
    /// The statement is cached by SQL text; don't call this re-entrantly with
    /// the same SQL from inside a `rows` mapper.
    public func run(_ sql: String, _ params: [SQLiteValue] = []) throws {
        let statement = try cachedStatement(sql)
        defer { statement.reset() }
        try statement.bind(params)
        while try statement.step() {}
    }

    /// Runs a query and maps every row. The mapper must not run the same SQL again.
    public func rows<T>(_ sql: String, _ params: [SQLiteValue] = [], _ map: (SQLiteStatement) throws -> T) throws -> [T] {
        let statement = try cachedStatement(sql)
        defer { statement.reset() }
        try statement.bind(params)
        var result: [T] = []
        while try statement.step() {
            result.append(try map(statement))
        }
        return result
    }

    /// First column of the first row as Int64; nil if no row or NULL.
    public func scalarInt64(_ sql: String, _ params: [SQLiteValue] = []) throws -> Int64? {
        let values = try rows(sql, params) { $0.optionalInt64(0) }
        return values.first ?? nil
    }

    /// First column of the first row as text; nil if no row or NULL.
    public func scalarText(_ sql: String, _ params: [SQLiteValue] = []) throws -> String? {
        let values = try rows(sql, params) { $0.text(0) }
        return values.first ?? nil
    }

    public var lastInsertRowID: Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    /// Rows modified by the most recent INSERT/UPDATE/DELETE.
    public var changedRowCount: Int {
        guard let handle else { return 0 }
        return Int(sqlite3_changes(handle))
    }

    // MARK: Transactions

    /// Runs `body` in a transaction: commits on return, rolls back on throw.
    /// Nested calls use savepoints, so an inner throw that the caller catches
    /// rolls back only the inner work.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        if transactionDepth == 0 {
            try execute("BEGIN IMMEDIATE")
            transactionDepth = 1
            defer { transactionDepth = 0 }
            do {
                let value = try body()
                try execute("COMMIT")
                return value
            } catch {
                if let handle, sqlite3_get_autocommit(handle) == 0 {
                    try? execute("ROLLBACK")
                }
                throw error
            }
        }
        let name = "sp\(transactionDepth)"
        try execute("SAVEPOINT \(name)")
        transactionDepth += 1
        defer { transactionDepth -= 1 }
        do {
            let value = try body()
            try execute("RELEASE \(name)")
            return value
        } catch {
            try? execute("ROLLBACK TO \(name)")
            try? execute("RELEASE \(name)")
            throw error
        }
    }

    // MARK: Schema version

    public var userVersion: Int32 {
        get throws {
            Int32(truncatingIfNeeded: try scalarInt64("PRAGMA user_version") ?? 0)
        }
    }

    public func setUserVersion(_ version: Int32) throws {
        // PRAGMA doesn't accept bound parameters.
        try execute("PRAGMA user_version = \(version)")
    }
}
