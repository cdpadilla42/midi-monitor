import Darwin

final class Store {
    static let sessionGap: Int64 = 15 * 60 * 1_000_000_000

    private let database: SQLiteDatabase
    private let device: String
    private let lockFD: Int32
    private var session: Int64?
    private var lastActivity: Int64?
    private var connection: Int64?

    init(path: String, device: String) throws {
        let lock = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw Failure("Cannot open lock for " + path) }

        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw Failure("Database already in use: " + path)
            }
            let database = try SQLiteDatabase(path: path, access: .readWrite)
            try database.execute(Self.schema)
            // A connection left open by a killed process has an unknown end time.
            try database.run("UPDATE connections SET end_reason='interrupted' WHERE end_reason IS NULL")
            let latest = try database.withStatement(
                "SELECT id, last_ns FROM sessions WHERE device=? ORDER BY id DESC LIMIT 1", [.text(device)]
            ) { row -> (Int64, Int64)? in
                guard try row.next() else { return nil }
                return (row.integer(0), row.integer(1))
            }
            self.database = database
            self.device = device
            self.lockFD = lock
            self.session = latest?.0
            self.lastActivity = latest?.1
        } catch {
            close(lock)
            throw error
        }
    }

    deinit { close(lockFD) }

    func transaction(_ body: () throws -> Void) throws {
        try database.execute("BEGIN IMMEDIATE")
        do {
            try body()
            try database.execute("COMMIT")
        } catch {
            try? database.execute("ROLLBACK")
            throw error // The writer terminates and reloads committed state on restart.
        }
    }

    func openConnection(uid: Int32, at time: Int64) throws {
        try database.run("INSERT INTO connections(device,endpoint_uid,opened_ns) VALUES(?,?,?)",
                         [.text(device), .integer(Int64(uid)), .integer(time)])
        connection = database.lastInsertID
    }

    func closeConnection(at time: Int64, reason: String) throws {
        guard let connection else { return }
        try database.run("UPDATE connections SET closed_ns=?, end_reason=? WHERE id=?",
                         [.integer(time), .text(reason), .integer(connection)])
        self.connection = nil
    }

    func append(_ message: Message) throws {
        guard let connection else { throw Failure("Message received outside a connection") }

        let isRecent = lastActivity.map { message.time - $0 <= Self.sessionGap } ?? false
        if message.isPlaying {
            try recordActivity(at: message.time, isRecent: isRecent)
        }

        let sessionID = message.isPlaying || isRecent ? session : nil
        try database.run("""
            INSERT INTO events(session_id,connection_id,received_ns,raw,type,channel,note,velocity,controller,value)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            """, [
                sessionID.map(SQLiteValue.integer) ?? .null,
                .integer(connection), .integer(message.time), .blob(message.bytes),
                .text(message.type.rawValue), .number(message.channel), .number(message.note),
                .number(message.velocity), .number(message.controller), .number(message.value)
            ])
    }

    private func recordActivity(at time: Int64, isRecent: Bool) throws {
        if !isRecent {
            try database.run("INSERT INTO sessions(device,first_ns,last_ns) VALUES(?,?,?)",
                             [.text(device), .integer(time), .integer(time)])
            session = database.lastInsertID
            lastActivity = time
        } else if let session, let lastActivity, time > lastActivity {
            try database.run("UPDATE sessions SET last_ns=? WHERE id=?", [.integer(time), .integer(session)])
            self.lastActivity = time
        }
    }

    private static let schema = """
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
        """
}
