import Foundation

struct Message {
    let time: Int64
    let bytes: [UInt8]

    private var status: UInt8 { bytes[0] }
    var channel: Int? { status < 0xf0 ? Int(status & 15) + 1 : nil }
    var first: Int? { bytes.count > 1 ? Int(bytes[1]) : nil }
    var second: Int? { bytes.count > 2 ? Int(bytes[2]) : nil }
    var type: String {
        switch status >> 4 {
        case 8: return "note_off"
        case 9: return second == 0 ? "note_off" : "note_on"
        case 10: return "poly_pressure"
        case 11: return "control_change"
        case 12: return "program_change"
        case 13: return "channel_pressure"
        case 14: return "pitch_bend"
        default: return status == 0xf0 ? "sysex" : "system"
        }
    }
    var isPlaying: Bool {
        // Channel mode commands (120...127) often accompany device setup.
        channel != nil && !(type == "control_change" && (first ?? 0) >= 120)
    }
}

struct Decoder {
    private var runningStatus: UInt8?
    private var bytes: [UInt8] = []
    private var start: Int64 = 0

    mutating func consume(_ packet: [UInt8], time: Int64, emit: (Message) throws -> Void) throws {
        for byte in packet {
            if byte >= 0xf8 {
                if byte != 0xf8 && byte != 0xfe {
                    try emit(Message(time: time, bytes: [byte]))
                }
                continue
            }
            if byte == 0xf7 && bytes.first == 0xf0 {
                bytes.append(byte)
                try emit(Message(time: start, bytes: bytes))
                bytes.removeAll(keepingCapacity: false)
                continue
            }
            if byte >= 0x80 {
                bytes = [byte]
                start = time
                runningStatus = byte < 0xf0 ? byte : nil
            } else {
                if bytes.isEmpty {
                    guard let runningStatus else { continue }
                    bytes = [runningStatus]
                    start = time
                }
                guard bytes.count < 1_048_576 else { throw Failure("SysEx exceeded 1 MiB") }
                bytes.append(byte)
            }
            let status = bytes[0]
            let length: Int
            switch status {
            case 0xf0: continue
            case 0xc0...0xdf, 0xf1, 0xf3: length = 2
            case 0x80...0xef, 0xf2: length = 3
            default: length = 1
            }
            if bytes.count == length {
                try emit(Message(time: start, bytes: bytes))
                bytes.removeAll(keepingCapacity: true)
            }
        }
    }
}
