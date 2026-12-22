import Darwin
import Foundation

struct PreviewEvent {
    let connection: Int64
    let time: Int64
    let type: MessageType?
    let channel: Int64?
    let pitch: Int64?
    let velocity: Int64?
    let controller: Int64?
    let value: Int64?
}

private struct PreviewNote: Encodable {
    let pitch: Int64
    let velocity: Int64
    var start: Int64
    var release: Int64
    var end: Int64
}

private struct PreviewClip: Encodable {
    let id: String
    let duration: Int64
    let notes: [PreviewNote]
    let cuts: [Int64]
}

enum PracticePreview {
    private struct Feed: Encodable {
        let clips: [PreviewClip]
    }

    private static let defaultOutput = FileManager.default.temporaryDirectory
        .appendingPathComponent("chrispadilla-piano-practice-preview.json")

    static func export(_ arguments: ArraySlice<String>) throws {
        var arguments = arguments
        var database = defaultDatabase
        var output = defaultOutput
        while let option = arguments.popFirst() {
            switch option {
            case "--db", "--output":
                let path = try arguments.value(for: option) as NSString
                let url = URL(fileURLWithPath: path.expandingTildeInPath)
                if option == "--db" { database = url } else { output = url }
            case "--help", "-h":
                print("piano-listener export-preview [--db PATH] [--output PATH]")
                return
            default: throw Failure("Unknown preview option " + option)
            }
        }

        let recording = try RecordingSnapshot(path: database.path)
        var clips: [PreviewClip] = []
        let cutoff = wallTime() - Store.sessionGap
        for session in try recording.completedSessions(before: cutoff) {
            var timeline = NoteTimeline(sessionStart: session.start)
            try recording.forEachPreviewEvent(session: session.id) { timeline.append($0) }
            let notes = timeline.finish()
            guard !notes.isEmpty else { continue }
            clips.append(makeClip(notes: notes, number: clips.count + 1))
            if clips.count == 3 { break }
        }
        let data = try JSONEncoder().encode(Feed(clips: clips))
        try writePreview(data, to: output)
        print("Wrote \(clips.count) practice clips to \(output.path)")
    }

    private static func makeClip(notes: [PreviewNote], number: Int) -> PreviewClip {
        let quietGap: Int64 = 280
        let longSilence: Int64 = 8_000
        let shortenedSilence: Int64 = 1_000
        let preferredDuration: Int64 = 38_000
        let excerptLengths: ClosedRange<Int64> = 30_000...45_000

        var cuts: [Int64] = []
        var quietEndings: [Int64] = []
        let start = notes[0].start
        var soundingUntil = start
        var removed: Int64 = 0
        let edited = notes.map { note in
            let gap = note.start - soundingUntil
            let silenceStart = soundingUntil - start - removed
            if gap >= quietGap {
                quietEndings.append(silenceStart)
            }
            if gap >= longSilence {
                cuts.append(silenceStart + shortenedSilence / 2)
                removed += gap - shortenedSilence
            }
            soundingUntil = max(soundingUntil, note.end)
            let offset = start + removed
            return PreviewNote(pitch: note.pitch, velocity: note.velocity, start: note.start - offset,
                               release: note.release - offset, end: note.end - offset)
        }
        let fullDuration = soundingUntil - start - removed
        quietEndings.append(fullDuration)
        let duration = quietEndings.filter { excerptLengths.contains($0) }
            .min { abs($0 - preferredDuration) < abs($1 - preferredDuration) }
            ?? min(fullDuration, excerptLengths.upperBound)

        let excerpt = edited.prefix { $0.start < duration }.map { note in
            PreviewNote(pitch: note.pitch, velocity: note.velocity, start: note.start,
                        release: min(note.release, duration), end: min(note.end, duration))
        }
        return PreviewClip(id: "clip-\(number)", duration: duration, notes: excerpt,
                           cuts: cuts.filter { $0 < duration })
    }

    private static func writePreview(_ data: Data, to output: URL) throws {
        var name = Array(output.deletingLastPathComponent().appendingPathComponent(".preview.XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&name)
        guard descriptor >= 0 else { throw Failure("Cannot create a preview file: \(String(cString: strerror(errno)))") }
        let temporaryPath = String(cString: name)
        defer { unlink(temporaryPath) }

        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        guard rename(temporaryPath, output.path) == 0 else {
            throw Failure("Cannot replace the preview file: \(String(cString: strerror(errno)))")
        }
    }
}

private struct NoteTimeline {
    private struct Key: Hashable {
        let channel: Int64
        let pitch: Int64
    }

    let sessionStart: Int64
    private var notes: [PreviewNote] = []
    private var pressed: [Key: Int] = [:]
    private var sustained: [Int64: [Int]] = [:]
    private var pedalsDown: Set<Int64> = []
    private var connection: Int64?
    private var lastTime: Int64 = 0

    init(sessionStart: Int64) {
        self.sessionStart = sessionStart
    }

    mutating func append(_ event: PreviewEvent) {
        var time = max(0, (event.time - sessionStart) / 1_000_000)
        if event.connection == connection {
            time = max(time, lastTime)
        } else {
            finishConnection()
            connection = event.connection
        }
        lastTime = time

        guard let channel = event.channel else { return }
        switch event.type {
        case .noteOn, .noteOff:
            guard let pitch = event.pitch else { return }
            let key = Key(channel: channel, pitch: pitch)
            release(key, at: time)
            if event.type == .noteOn, let velocity = event.velocity, velocity > 0 {
                pressed[key] = notes.count
                notes.append(PreviewNote(pitch: pitch, velocity: velocity, start: time,
                                         release: time, end: time))
            }
        case .controlChange:
            switch event.controller {
            case 64:
                if let value = event.value, value >= 64 {
                    pedalsDown.insert(channel)
                } else {
                    liftPedal(channel, at: time)
                }
            case 120, 121, 123:
                if event.controller != 121 {
                    for key in pressed.keys where key.channel == channel { release(key, at: time) }
                }
                if event.controller != 123 { liftPedal(channel, at: time) }
            default: break
            }
        default: break
        }
    }

    mutating func finish() -> [PreviewNote] {
        finishConnection()
        return notes.sorted { $0.start < $1.start }
    }

    private mutating func release(_ key: Key, at time: Int64) {
        guard let index = pressed.removeValue(forKey: key) else { return }
        let releaseTime = max(notes[index].start + 1, time)
        notes[index].release = releaseTime
        notes[index].end = releaseTime
        if pedalsDown.contains(key.channel) { sustained[key.channel, default: []].append(index) }
    }

    private mutating func liftPedal(_ channel: Int64, at time: Int64) {
        pedalsDown.remove(channel)
        for index in sustained.removeValue(forKey: channel) ?? [] {
            notes[index].end = max(notes[index].release, time)
        }
    }

    private mutating func finishConnection() {
        for channel in pedalsDown { liftPedal(channel, at: lastTime) }
        for (key, index) in pressed {
            // A disconnected keyboard can leave a note without a release message.
            release(key, at: min(lastTime, notes[index].start + 250))
        }
    }
}
