import Foundation

struct PracticeSync {
    enum Selection {
        case one(sessionID: Int64)
        case automatic(project: String, firstSession: Int64, includeActive: Bool)
    }

    typealias Upload = (UploadBatch) async throws -> Void

    let database: URL
    let selection: Selection
    var pageSize = 500
    var maxBytes = 4 * 1024 * 1024

    func run(
        now: Int64 = wallTime(),
        upload: Upload? = nil,
        report: (String) -> Void = { print($0) }
    ) async throws {
        let dryRun = upload == nil
        var acknowledged = 0
        do {
            let recording = try RecordingSnapshot(path: database.path)
            let (sessions, progress) = try sessionsToSync(in: recording, now: now, dryRun: dryRun)
            if sessions.isEmpty && dryRun { report("No sessions need syncing.") }

            for pending in sessions {
                let session = try recording.session(pending.id)
                var lastEventID = pending.afterEvent
                var eventCount = 0
                var batchCount = 0

                while let page = try recording.eventPage(
                    sessionID: session.id, after: lastEventID, limit: pageSize, maxBytes: maxBytes
                ) {
                    var remainingEvents = page.events[...]
                    while !remainingEvents.isEmpty {
                        let batch = try UploadBatch.encodePrefix(
                            of: remainingEvents, session: session, connections: page.connections, maxBytes: maxBytes
                        )
                        if let upload {
                            try await upload(batch)
                            acknowledged += batch.eventCount
                            try progress?.acknowledge(session: session.id, through: batch.lastEventID)
                        }
                        eventCount += batch.eventCount
                        batchCount += 1
                        lastEventID = batch.lastEventID
                        remainingEvents = remainingEvents.dropFirst(batch.eventCount)
                    }
                }

                let verb = dryRun ? "would upload" : "uploaded"
                report("Session \(session.id): \(verb) \(eventCount) events in \(batchCount) batches.")
            }
        } catch {
            var message = "Sync stopped after \(acknowledged) acknowledged events: \(error.localizedDescription)"
            if error is UploadHTTPError {
                switch selection {
                case .one: message += " Rerun to retry."
                case .automatic: message += " Automatic sync will retry on its next run."
                }
            }
            throw Failure(message)
        }
    }

    private func sessionsToSync(
        in recording: RecordingSnapshot, now: Int64, dryRun: Bool
    ) throws -> ([PendingSession], SyncProgress?) {
        switch selection {
        case .one(let sessionID):
            return ([PendingSession(id: sessionID, afterEvent: 0)], nil)
        case let .automatic(project, firstSession, includeActive):
            let progress = try SyncProgress(recordingPath: database.path, project: project, dryRun: dryRun)
            let cutoff = includeActive ? nil : now - Store.sessionGap
            let sessions = try recording.readySessions(
                from: firstSession, before: cutoff, progress: progress?.eventIDs() ?? [:]
            )
            return (sessions, progress)
        }
    }
}
