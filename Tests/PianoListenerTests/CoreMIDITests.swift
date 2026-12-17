import CoreMIDI
import Foundation
import SQLite3
import XCTest

final class CoreMIDITests: XCTestCase {
    func testHotPlugCaptureAndShutdown() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let database = temp.appendingPathComponent("practice.sqlite3")
        let script = temp.appendingPathComponent("test-sync.py")
        let uploaderPID = temp.appendingPathComponent("uploader.pid")
        try """
        import os
        from pathlib import Path
        import sys
        import time
        assert sys.argv[1:] == [
            "--automatic", "--db", str(Path(__file__).with_name("practice.sqlite3")),
            "--project-ref", "abcdefghijklmnopqrst", "--from-session", "3", "--include-active",
        ]
        Path(__file__).with_name("uploader.pid").write_text(str(os.getpid()))
        time.sleep(30)
        """.write(to: script, atomically: true, encoding: .utf8)
        let name = "PianoListenerTest-" + UUID().uuidString
        let listener = Process()
        listener.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("piano-listener")
        listener.arguments = [
            "--device", name, "--db", database.path, "--sync-script", script.path,
            "--sync-project", "abcdefghijklmnopqrst", "--sync-from-session", "3", "--sync-live"
        ]
        try listener.run()
        defer {
            if listener.isRunning {
                kill(listener.processIdentifier, SIGKILL)
                listener.waitUntilExit()
            }
        }
        func waitFor(_ predicate: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !predicate() {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw NSError(domain: "Timed out waiting for listener", code: 1)
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        try waitFor { FileManager.default.fileExists(atPath: database.path) }
        try waitFor { FileManager.default.fileExists(atPath: uploaderPID.path) }
        let pid = try XCTUnwrap(Int32(String(contentsOf: uploaderPID, encoding: .utf8)))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        func count(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return Int(sqlite3_column_int64(stmt, 0))
        }

        var client: MIDIClientRef = 0
        XCTAssertEqual(MIDIClientCreateWithBlock(name as CFString, &client, nil), noErr)
        defer { MIDIClientDispose(client) }
        for attempt in 1...2 {
            var source: MIDIEndpointRef = 0
            XCTAssertEqual(MIDISourceCreate(client, name as CFString, &source), noErr)
            try waitFor { count("SELECT count(*) FROM connections") == attempt }
            var list = MIDIPacketList()
            let packetSize = MemoryLayout<MIDIPacketList>.size
            let bytes: [UInt8] = [0xfe, 0xb0,64,127, 0x90,60,82, 0x90,60,0, 0xb0,64,0, 0xf8]
            withUnsafeMutablePointer(to: &list) { packets in
                let first = MIDIPacketListInit(packets)
                XCTAssertNotNil(MIDIPacketListAdd(packets, packetSize, first, 0, bytes.count, bytes))
                XCTAssertEqual(MIDIReceived(source, packets), noErr)
            }
            try waitFor { count("SELECT count(*) FROM events") == attempt * 4 }
            if attempt == 1 {
                MIDIEndpointDispose(source)
                try waitFor { count("SELECT count(*) FROM connections WHERE end_reason='disconnected'") == 1 }
            } else {
                listener.terminate()
                try waitFor { !listener.isRunning }
                MIDIEndpointDispose(source)
            }
        }
        XCTAssertEqual(listener.terminationStatus, 0)
        try waitFor { kill(pid, 0) != 0 }
        XCTAssertEqual(count("SELECT count(*) FROM connections WHERE end_reason='shutdown'"), 1)
        XCTAssertEqual(count("SELECT count(*) FROM sessions"), 1)
        XCTAssertEqual(count("SELECT count(*) FROM events WHERE type='note_off' AND hex(raw)='903C00'"), 2)
    }
}
