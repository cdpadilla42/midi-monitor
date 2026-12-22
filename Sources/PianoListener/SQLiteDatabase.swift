import Foundation
import SQLite3

struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

enum SQLiteValue {
    case text(String)
    case integer(Int64)
    case blob([UInt8])
    case null

    static func number(_ value: Int?) -> Self {
        value.map { .integer(Int64($0)) } ?? .null
    }
}

final class SQLiteDatabase {
    enum Access {
        case readOnly, readWrite
    }

    private let handle: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]

    init(path: String, access: Access) throws {
        var database: OpaquePointer?
        let flags = access == .readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let status = sqlite3_open_v2(path, &database, flags, nil)
        guard status == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "could not open database"
            sqlite3_close(database)
            throw Failure("\(path): \(message)")
        }
        handle = database
        sqlite3_busy_timeout(handle, 3_000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(handle)
    }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(handle) }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func run(_ sql: String, _ values: [SQLiteValue] = []) throws {
        try withStatement(sql, values) { statement in
            try check(sqlite3_step(statement.handle), expected: SQLITE_DONE)
        }
    }

    func withStatement<Result>(
        _ sql: String, _ values: [SQLiteValue] = [], _ body: (SQLiteStatement) throws -> Result
    ) throws -> Result {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let cursor = SQLiteStatement(handle: statement, database: self)
        for (offset, value) in values.enumerated() {
            try cursor.bind(value, at: Int32(offset + 1))
        }
        return try body(cursor)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw Failure("Empty SQLite statement") }
        statements[sql] = statement
        return statement
    }

    fileprivate func check(_ status: Int32, expected: Int32 = SQLITE_OK) throws {
        guard status == expected else { throw Failure(String(cString: sqlite3_errmsg(handle))) }
    }
}

struct SQLiteStatement {
    fileprivate let handle: OpaquePointer
    fileprivate let database: SQLiteDatabase

    func next() throws -> Bool {
        let status = sqlite3_step(handle)
        if status == SQLITE_ROW { return true }
        try database.check(status, expected: SQLITE_DONE)
        return false
    }

    func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }

    func optionalInteger(_ column: Int32) -> Int64? {
        sqlite3_column_type(handle, column) == SQLITE_NULL ? nil : integer(column)
    }

    func text(_ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(handle, column) else { return nil }
        let count = Int(sqlite3_column_bytes(handle, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    fileprivate func bind(_ value: SQLiteValue, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let status: Int32
        switch value {
        case .text(let text):
            status = sqlite3_bind_text(handle, index, text, -1, transient)
        case .integer(let number):
            status = sqlite3_bind_int64(handle, index, number)
        case .blob(let bytes):
            status = bytes.withUnsafeBytes {
                sqlite3_bind_blob(handle, index, $0.baseAddress, Int32($0.count), transient)
            }
        case .null:
            status = sqlite3_bind_null(handle, index)
        }
        try database.check(status)
    }
}
