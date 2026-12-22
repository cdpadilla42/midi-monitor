import XCTest
import SQLite3
@testable import PianoListener

final class ListenerTests: XCTestCase {
    func testPackedMessagesRunningStatusRealtimeAndSplitSysEx() throws {
        var decoder = Decoder()
        var messages: [Message] = []
        for packet: [UInt8] in [[0xfe, 0x90, 60], [0xf8, 85, 60, 0, 0xb0, 64, 127, 0xf0, 1], [2, 0xfe, 0xf7]] {
            try decoder.consume(packet, time: Int64(messages.count)) { messages.append($0) }
        }
        XCTAssertEqual(messages.map(\.type), [.noteOn, .noteOff, .controlChange, .sysex])
        XCTAssertEqual(messages.map(\.bytes), [[0x90,60,85], [0x90,60,0], [0xb0,64,127], [0xf0,1,2,0xf7]])
        XCTAssertEqual(messages[1].channel, 1)
    }

    func testIdleBoundaryReconnectAndRestart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("test.sqlite").path
        let gap = Store.sessionGap
        do {
            let store = try Store(path: path, device: "piano")
            try store.transaction {
                try store.openConnection(uid: 8, at: 0)
                try store.append(Message(time: 0, bytes: [0xfa]))
                try store.append(Message(time: 1, bytes: [0x90, 60, 75]))
                try store.append(Message(time: gap, bytes: [0x90, 60, 0]))
                try store.closeConnection(at: gap + 1, reason: "disconnected")
            }
        }
        do {
            let store = try Store(path: path, device: "piano")
            try store.transaction {
                try store.openConnection(uid: 8, at: gap + 2)
                try store.append(Message(time: 2 * gap, bytes: [0xb0, 64, 127]))
                try store.append(Message(time: 3 * gap, bytes: [0xfa]))
                try store.append(Message(time: 3 * gap + 1, bytes: [0x90, 62, 91]))
                try store.closeConnection(at: 3 * gap + 2, reason: "shutdown")
            }
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        func query(_ sql: String) throws -> [String] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw Failure("query failed") }
            defer { sqlite3_finalize(stmt) }
            var rows: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW { rows.append(String(cString: sqlite3_column_text(stmt, 0))) }
            return rows
        }
        XCTAssertEqual(try query("SELECT coalesce(session_id,0) FROM events ORDER BY id"), ["0","1","1","1","1","2"])
        XCTAssertEqual(try query("SELECT last_ns FROM sessions ORDER BY id"), [String(2 * gap), String(3 * gap + 1)])
        XCTAssertEqual(try query("SELECT end_reason FROM connections ORDER BY id"), ["disconnected","shutdown"])
        XCTAssertEqual(try query("SELECT velocity FROM events WHERE type='note_off'"), ["0"])
    }
}
