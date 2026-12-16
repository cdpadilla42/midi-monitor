import Foundation
import SQLite3

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

private enum Value {
    case text(String), int(Int64), blob([UInt8]), null
    static func number(_ value: Int?) -> Self { value.map { .int(Int64($0)) } ?? .null }
}

final class Store {
    static let gap: Int64 = 900_000_000_000
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private let device: String
    private let lockFD: Int32
    private var session: Int64?
    private var lastActivity: Int64?
    private var connection: Int64?

    init(path: String, device: String) throws {
        self.device = device
        lockFD = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { throw Failure("Cannot open lock for " + path) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw Failure("Database already in use: " + path) }
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw error() }
        sqlite3_busy_timeout(db, 3000)
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS sessions (
                id INTEGER PRIMARY KEY, device TEXT NOT NULL, first_ns INTEGER NOT NULL, last_ns INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS session_device ON sessions(device, id);
            CREATE TABLE IF NOT EXISTS connections (
                id INTEGER PRIMARY KEY, device TEXT NOT NULL, endpoint_uid INTEGER,
                opened_ns INTEGER NOT NULL, closed_ns INTEGER, end_reason TEXT
            );
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY, session_id INTEGER REFERENCES sessions,
                connection_id INTEGER NOT NULL REFERENCES connections, received_ns INTEGER NOT NULL,
                raw BLOB NOT NULL, type TEXT NOT NULL, channel INTEGER,
                note INTEGER, velocity INTEGER, controller INTEGER, value INTEGER
            );
            CREATE INDEX IF NOT EXISTS session_events ON events(session_id, id);
            """)
        // An open interval left by a killed process has an unknown end time.
        try run("UPDATE connections SET end_reason='interrupted' WHERE end_reason IS NULL")
        let sql = "SELECT id, last_ns FROM sessions WHERE device=? ORDER BY id DESC LIMIT 1"
        let statement = try prepare(sql, [.text(device)])
        defer { sqlite3_reset(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            session = sqlite3_column_int64(statement, 0)
            lastActivity = sqlite3_column_int64(statement, 1)
        case SQLITE_DONE: break
        default: throw error()
        }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
        if lockFD >= 0 { close(lockFD) }
    }

    private func error() -> Failure { Failure(String(cString: sqlite3_errmsg(db))) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        let stmt: OpaquePointer
        if let cached = statements[sql] {
            stmt = cached
        } else {
            var compiled: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &compiled, nil) == SQLITE_OK, let compiled else { throw error() }
            statements[sql] = compiled
            stmt = compiled
        }
        sqlite3_reset(stmt)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text): result = sqlite3_bind_text(stmt, index, text, -1, transient)
            case .int(let number): result = sqlite3_bind_int64(stmt, index, number)
            case .blob(let bytes):
                result = bytes.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
            case .null: result = sqlite3_bind_null(stmt, index)
            }
            guard result == SQLITE_OK else { throw error() }
        }
        return stmt
    }

    private func run(_ sql: String, _ values: [Value] = []) throws {
        let stmt = try prepare(sql, values)
        defer { sqlite3_reset(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error // The writer terminates on failure and reloads committed state on restart.
        }
    }

    func openConnection(uid: Int32, at time: Int64) throws {
        try run("INSERT INTO connections(device,endpoint_uid,opened_ns) VALUES(?,?,?)",
                [.text(device), .int(Int64(uid)), .int(time)])
        connection = sqlite3_last_insert_rowid(db)
    }

    func closeConnection(at time: Int64, reason: String) throws {
        guard let connection else { return }
        try run("UPDATE connections SET closed_ns=?, end_reason=? WHERE id=?",
                [.int(time), .text(reason), .int(connection)])
        self.connection = nil
    }

    func append(_ message: Message) throws {
        guard let connection else { throw Failure("Message received outside a connection") }
        let time = message.time
        let isRecent = lastActivity.map { time - $0 <= Self.gap } ?? false
        if message.isPlaying {
            if !isRecent {
                try run("INSERT INTO sessions(device,first_ns,last_ns) VALUES(?,?,?)",
                        [.text(device), .int(time), .int(time)])
                session = sqlite3_last_insert_rowid(db)
                lastActivity = time
            } else if let session, let lastActivity, time > lastActivity {
                try run("UPDATE sessions SET last_ns=? WHERE id=?", [.int(time), .int(session)])
                self.lastActivity = time
            }
        }
        let sessionID = (message.isPlaying || isRecent) ? session : nil
        let note = ["note_on", "note_off", "poly_pressure"].contains(message.type)
        let velocity = message.type == "note_on" || message.type == "note_off"
        let control = message.type == "control_change"
        try run("INSERT INTO events(session_id,connection_id,received_ns,raw,type,channel,note,velocity,controller,value) VALUES(?,?,?,?,?,?,?,?,?,?)", [
            sessionID.map(Value.int) ?? .null, .int(connection), .int(time), .blob(message.bytes),
            .text(message.type), .number(message.channel), .number(note ? message.first : nil),
            .number(velocity ? message.second : nil), .number(control ? message.first : nil),
            .number(control ? message.second : nil)
        ])
    }
}
