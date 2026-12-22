enum MessageType: String {
    case noteOff = "note_off"
    case noteOn = "note_on"
    case polyPressure = "poly_pressure"
    case controlChange = "control_change"
    case programChange = "program_change"
    case channelPressure = "channel_pressure"
    case pitchBend = "pitch_bend"
    case sysex, system
}

struct Message {
    let time: Int64
    let bytes: [UInt8]

    private var status: UInt8 { bytes[0] }
    var channel: Int? { status < 0xf0 ? Int(status & 15) + 1 : nil }
    var first: Int? { bytes.count > 1 ? Int(bytes[1]) : nil }
    var second: Int? { bytes.count > 2 ? Int(bytes[2]) : nil }
    var type: MessageType {
        switch status >> 4 {
        case 8: return .noteOff
        case 9: return second == 0 ? .noteOff : .noteOn
        case 10: return .polyPressure
        case 11: return .controlChange
        case 12: return .programChange
        case 13: return .channelPressure
        case 14: return .pitchBend
        default: return status == 0xf0 ? .sysex : .system
        }
    }
    var note: Int? {
        switch type {
        case .noteOn, .noteOff, .polyPressure: return first
        default: return nil
        }
    }
    var velocity: Int? { type == .noteOn || type == .noteOff ? second : nil }
    var controller: Int? { type == .controlChange ? first : nil }
    var value: Int? { type == .controlChange ? second : nil }

    var isPlaying: Bool {
        // Channel mode commands (120...127) often accompany device setup.
        channel != nil && (controller ?? 0) < 120
    }
}

struct Decoder {
    private var runningStatus: UInt8?
    private var bytes: [UInt8] = []
    private var start: Int64 = 0

    static func isClockOrActiveSensing(_ byte: UInt8) -> Bool {
        byte == 0xf8 || byte == 0xfe
    }

    mutating func consume(_ packet: [UInt8], time: Int64, emit: (Message) throws -> Void) throws {
        for byte in packet {
            if byte >= 0xf8 {
                if !Self.isClockOrActiveSensing(byte) {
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
