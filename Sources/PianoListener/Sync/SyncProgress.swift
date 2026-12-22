import Foundation

struct SyncProgress {
    private let database: SQLiteDatabase
    private let project: String

    init?(recordingPath: String, project: String, dryRun: Bool) throws {
        let path = recordingPath + ".sync-state"
        if dryRun && !FileManager.default.fileExists(atPath: path) { return nil }

        self.project = project
        database = try SQLiteDatabase(path: path, access: dryRun ? .readOnly : .readWrite)
        if !dryRun {
            try database.execute("""
                CREATE TABLE IF NOT EXISTS sync_progress (
                    project_ref TEXT NOT NULL,
                    session_id INTEGER NOT NULL,
                    event_id INTEGER NOT NULL,
                    PRIMARY KEY (project_ref, session_id)
                )
                """)
        }
    }

    func eventIDs() throws -> [Int64: Int64] {
        try database.withStatement(
            "SELECT session_id, event_id FROM sync_progress WHERE project_ref = ?", [.text(project)]
        ) { row in
            var events: [Int64: Int64] = [:]
            while try row.next() { events[row.integer(0)] = row.integer(1) }
            return events
        }
    }

    func acknowledge(session: Int64, through event: Int64) throws {
        try database.run("""
            INSERT INTO sync_progress VALUES (?, ?, ?)
            ON CONFLICT (project_ref, session_id) DO UPDATE
            SET event_id = max(sync_progress.event_id, excluded.event_id)
            """, [.text(project), .integer(session), .integer(event)])
    }
}
