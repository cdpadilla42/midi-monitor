struct PendingSession {
    let id: Int64
    let afterEvent: Int64
}

struct RecordingSnapshot {
    struct EventPage {
        let events: [UploadEvent]
        let connections: [Int64: UploadConnection]
    }

    private let database: SQLiteDatabase

    init(path: String) throws {
        database = try SQLiteDatabase(path: path, access: .readOnly)
        // Session summaries, connections, and events must come from the same snapshot.
        try database.execute("BEGIN")
    }

    func completedSessions(before cutoff: Int64) throws -> [(id: Int64, start: Int64)] {
        try database.withStatement("""
            SELECT id, first_ns FROM sessions WHERE last_ns < ? ORDER BY first_ns DESC, id DESC
            """, [.integer(cutoff)]) { row in
            var sessions: [(id: Int64, start: Int64)] = []
            while try row.next() {
                sessions.append((row.integer(0), row.integer(1)))
            }
            return sessions
        }
    }

    func forEachPreviewEvent(session: Int64, _ visit: (PreviewEvent) -> Void) throws {
        try database.withStatement("""
            SELECT connection_id, received_ns, type, channel, note, velocity, controller, value
            FROM events WHERE session_id = ? ORDER BY id
            """, [.integer(session)]) { row in
            while try row.next() {
                visit(PreviewEvent(
                    connection: row.integer(0), time: row.integer(1),
                    type: row.text(2).flatMap(MessageType.init(rawValue:)), channel: row.optionalInteger(3),
                    pitch: row.optionalInteger(4), velocity: row.optionalInteger(5),
                    controller: row.optionalInteger(6), value: row.optionalInteger(7)
                ))
            }
        }
    }

    func readySessions(from firstSession: Int64, before cutoff: Int64?, progress: [Int64: Int64]) throws -> [PendingSession] {
        try database.withStatement("""
            SELECT s.id, (SELECT max(e.id) FROM events e WHERE e.session_id = s.id)
            FROM sessions s
            WHERE s.id >= ?1 AND (?2 IS NULL OR s.last_ns < ?2)
            ORDER BY s.id
            """, [.integer(firstSession), cutoff.map(SQLiteValue.integer) ?? .null]) { row in
            var sessions: [PendingSession] = []
            while try row.next() {
                let id = row.integer(0)
                let afterEvent = progress[id, default: 0]
                if let newestEvent = row.optionalInteger(1), newestEvent > afterEvent {
                    sessions.append(PendingSession(id: id, afterEvent: afterEvent))
                }
            }
            return sessions
        }
    }

    func session(_ id: Int64) throws -> UploadSession {
        try database.withStatement(
            "SELECT id, device, first_ns, last_ns FROM sessions WHERE id = ?", [.integer(id)]
        ) { row in
            guard try row.next(), let device = row.text(1) else { throw Failure("Session \(id) does not exist.") }
            return UploadSession(id: row.integer(0), device: device, firstNs: row.integer(2), lastNs: row.integer(3))
        }
    }

    func eventPage(sessionID: Int64, after eventID: Int64, limit: Int, maxBytes: Int) throws -> EventPage? {
        let events = try events(for: sessionID, after: eventID, limit: limit, maxBytes: maxBytes)
        guard !events.isEmpty else { return nil }

        var connections: [Int64: UploadConnection] = [:]
        for event in events where connections[event.connectionId] == nil {
            connections[event.connectionId] = try connection(event.connectionId)
        }
        return EventPage(events: events, connections: connections)
    }

    private func connection(_ id: Int64) throws -> UploadConnection {
        try database.withStatement("""
            SELECT id, device, endpoint_uid, opened_ns, closed_ns, end_reason FROM connections WHERE id = ?
            """, [.integer(id)]) { row in
            guard try row.next(), let device = row.text(1) else { throw Failure("Connection \(id) does not exist.") }
            return UploadConnection(
                id: id, device: device, endpointUid: row.optionalInteger(2), openedNs: row.integer(3),
                closedNs: row.optionalInteger(4).map(String.init), endReason: row.text(5)
            )
        }
    }

    private func events(for session: Int64, after event: Int64, limit: Int, maxBytes: Int) throws -> [UploadEvent] {
        try database.withStatement("""
            SELECT id, connection_id, received_ns, hex(raw), type, channel, note, velocity, controller, value
            FROM events WHERE session_id = ? AND id > ? ORDER BY id LIMIT ?
            """, [.integer(session), .integer(event), .integer(Int64(limit))]) { row in
            var events: [UploadEvent] = []
            var hexBytes = 0
            while try row.next() {
                guard let rawHex = row.text(3), let type = row.text(4) else {
                    throw Failure("Event \(row.integer(0)) is missing MIDI data.")
                }
                // Cap the memory used by pages with multiple large SysEx events.
                hexBytes += rawHex.utf8.count
                if !events.isEmpty && hexBytes > maxBytes { break }
                events.append(UploadEvent(
                    id: row.integer(0), connectionId: row.integer(1), receivedNs: row.integer(2),
                    rawHex: rawHex, type: type, channel: row.optionalInteger(5), note: row.optionalInteger(6),
                    velocity: row.optionalInteger(7), controller: row.optionalInteger(8), value: row.optionalInteger(9)
                ))
            }
            return events
        }
    }
}
