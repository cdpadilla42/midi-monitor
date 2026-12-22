import Foundation
import XCTest
@testable import PianoListener

final class PracticeSyncTests: XCTestCase {
    func testAutomaticSyncResumesAfterFailureAndUploadsNewEvents() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let path = folder.appendingPathComponent("recording.sqlite3")
        let now: Int64 = 1_797_523_272_000_000_003
        let cutoff = now - Store.sessionGap
        let project = "abcdefghijklmnopqrst"
        let state = path.path + ".sync-state"
        let writer = try Store(path: path.path, device: "piano")
        let fixture = try SQLiteDatabase(path: path.path, access: .readWrite)
        try fixture.execute("""
            INSERT INTO connections VALUES (1, 'piano', -1, 1, NULL, NULL);
            INSERT INTO sessions VALUES
              (1, 'piano', 1, \(cutoff - 2)),
              (2, 'piano', 1, \(cutoff - 1)),
              (3, 'piano', 1, \(cutoff)),
              (4, 'piano', 1, \(cutoff + 1));
            """)
        func insertEvent(id: Int64, session: Int64, time: Int64) throws {
            try fixture.run("""
                INSERT INTO events VALUES (?, ?, 1, ?, x'904040', 'note_on', 1, 64, 64, NULL, NULL)
                """, [.integer(id), .integer(session), .integer(time)])
        }
        try insertEvent(id: 1, session: 1, time: cutoff - 2)
        try insertEvent(id: 2, session: 2, time: cutoff - 2)
        try insertEvent(id: 3, session: 2, time: cutoff - 1)
        try insertEvent(id: 4, session: 2, time: cutoff - 1)
        try insertEvent(id: 5, session: 3, time: cutoff)
        try insertEvent(id: 6, session: 4, time: cutoff + 1)

        var uploads: [[String]] = []
        var reports: [String] = []
        let recordUpload: PracticeSync.Upload = { batch in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: batch.payload) as? [String: Any])
            let events = try XCTUnwrap(json["events"] as? [[String: Any]])
            let connections = try XCTUnwrap(json["connections"] as? [[String: Any]])
            let session = try XCTUnwrap(json["session"] as? [String: Any])
            XCTAssertEqual(events.count, batch.eventCount)
            XCTAssertEqual(connections.count, 1)
            XCTAssertEqual(connections.first?["id"] as? String, "1")
            XCTAssertEqual(connections.first?["endpoint_uid"] as? Int, -1)
            XCTAssertEqual(events.first?["connection_id"] as? String, "1")
            XCTAssertEqual(events.first?["raw_hex"] as? String, "904040")
            uploads.append(try events.map { try XCTUnwrap($0["id"] as? String) })
            if uploads == [["2", "3"]] {
                XCTAssertEqual(events.first?["received_ns"] as? String, String(cutoff - 2))
                XCTAssertEqual(session["last_ns"] as? String, String(cutoff - 1))
            }
            if uploads == [["2", "3"], ["4"]] { throw UploadHTTPError(status: 503) }
        }

        func run(now: Int64, dryRun: Bool = false, live: Bool = false) async throws {
            let sync = PracticeSync(
                database: path,
                selection: .automatic(project: project, firstSession: 2, includeActive: live),
                pageSize: 2
            )
            try await sync.run(now: now, upload: dryRun ? nil : recordUpload, report: { reports.append($0) })
        }

        try await run(now: now, dryRun: true)
        XCTAssertEqual(reports, ["Session 2: would upload 3 events in 2 batches."])
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state))

        do {
            try await run(now: now)
            XCTFail("Expected the second batch to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("2 acknowledged events"))
        }
        XCTAssertEqual(uploads, [["2", "3"], ["4"]])

        try await run(now: now)
        XCTAssertEqual(uploads, [["2", "3"], ["4"], ["4"]])
        try await run(now: now, dryRun: true)
        XCTAssertEqual(reports.last, "No sessions need syncing.")
        try await run(now: now)
        XCTAssertEqual(uploads.count, 3)

        try await run(now: now + 1)
        XCTAssertEqual(uploads.last, ["5"])
        try await run(now: now, live: true)
        XCTAssertEqual(uploads.last, ["6"])
        try fixture.run("UPDATE sessions SET last_ns = ? WHERE id = 4", [.integer(now)])
        try insertEvent(id: 7, session: 4, time: now)
        try await run(now: now, live: true)
        XCTAssertEqual(uploads, [["2", "3"], ["4"], ["4"], ["5"], ["6"], ["7"]])
        try await run(now: now, live: true)
        XCTAssertEqual(uploads.count, 6)
        withExtendedLifetime(writer) {}
    }
}
