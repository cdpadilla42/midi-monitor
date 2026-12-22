import Foundation

// JSON numbers lose precision in JavaScript above 2^53.
@propertyWrapper
struct StringInteger: Encodable {
    var wrappedValue: Int64

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(wrappedValue))
    }
}

struct UploadSession: Encodable {
    @StringInteger var id: Int64
    let device: String
    @StringInteger var firstNs: Int64
    @StringInteger var lastNs: Int64
}

struct UploadConnection: Encodable {
    @StringInteger var id: Int64
    let device: String
    let endpointUid: Int64?
    @StringInteger var openedNs: Int64
    let closedNs: String?
    let endReason: String?
}

struct UploadEvent: Encodable {
    @StringInteger var id: Int64
    @StringInteger var connectionId: Int64
    @StringInteger var receivedNs: Int64
    let rawHex: String
    let type: String
    let channel: Int64?
    let note: Int64?
    let velocity: Int64?
    let controller: Int64?
    let value: Int64?
}

struct UploadBatch {
    let payload: Data
    let eventCount: Int
    let lastEventID: Int64

    private struct Body: Encodable {
        let session: UploadSession
        let connections: [UploadConnection]
        let events: [UploadEvent]
    }

    static func encodePrefix(
        of events: ArraySlice<UploadEvent>, session: UploadSession,
        connections: [Int64: UploadConnection], maxBytes: Int
    ) throws -> UploadBatch {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase

        // A page can exceed the byte limit even when it fits the event limit.
        var prefix = events
        while let lastEvent = prefix.last {
            var included: Set<Int64> = []
            let usedConnections = prefix.compactMap { event in
                included.insert(event.connectionId).inserted ? connections[event.connectionId] : nil
            }
            let body = Body(session: session, connections: usedConnections, events: Array(prefix))
            let payload = try encoder.encode(body)
            if payload.count <= maxBytes {
                return UploadBatch(payload: payload, eventCount: prefix.count, lastEventID: lastEvent.id)
            }

            guard prefix.count > 1 else { throw Failure("A single event exceeds the upload size limit.") }
            prefix = prefix.prefix(prefix.count / 2)
        }
        throw Failure("Cannot encode an empty upload batch.")
    }
}
