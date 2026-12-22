import CoreMIDI
import Foundation
import Darwin

final class Capture {
    private let device: String
    private let writer: CaptureWriter
    private var client: MIDIClientRef = 0
    private var port: MIDIPortRef = 0
    private var activeSource: MIDIEndpointRef?
    private var connectionToken = 0

    init(device: String, store: Store) {
        self.device = device
        writer = CaptureWriter(store: store)
    }

    func start() throws {
        let clientStatus = MIDIClientCreateWithBlock("Piano Listener" as CFString, &client) { [weak self] notification in
            switch notification.pointee.messageID {
            case .msgSetupChanged, .msgObjectAdded, .msgObjectRemoved, .msgPropertyChanged:
                DispatchQueue.main.async { self?.refresh() }
            default: break
            }
        }
        try checkMIDI(clientStatus, "Create client")

        let portStatus = MIDIInputPortCreateWithBlock(client, "Piano input" as CFString, &port) { [writer] list, context in
            guard let context else { return }
            writer.receive(list, token: Int(bitPattern: context))
        }
        try checkMIDI(portStatus, "Create input port")
        refresh()
    }

    private func refresh() {
        let matches = sources().filter { sourceName($0) == device }
        let next = matches.count == 1 ? matches[0] : nil
        guard activeSource != next else { return }
        if let activeSource {
            MIDIPortDisconnectSource(port, activeSource)
            writer.closed("disconnected")
        }
        activeSource = nil
        guard let next else { return }
        var uid: Int32 = 0
        MIDIObjectGetIntegerProperty(next, kMIDIPropertyUniqueID, &uid)
        connectionToken += 1
        writer.opened(connectionToken, uid: uid)
        let status = MIDIPortConnectSource(port, next, UnsafeMutableRawPointer(bitPattern: connectionToken))
        if status != noErr {
            writer.closed("connect_failed")
            writer.finish()
            exitWithError("Connect failed (Core MIDI status \(status))")
        }
        activeSource = next
    }

    func stop() {
        if let activeSource { MIDIPortDisconnectSource(port, activeSource) }
        writer.closed("shutdown")
        MIDIClientDispose(client)
        writer.finish()
    }
}

private func checkMIDI(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw Failure("\(operation) failed (Core MIDI status \(status))") }
}

func sourceName(_ source: MIDIEndpointRef) -> String {
    var name: Unmanaged<CFString>?
    MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name)
    return name?.takeRetainedValue() as String? ?? "(unnamed)"
}

func sources() -> [MIDIEndpointRef] {
    (0..<MIDIGetNumberOfSources()).map(MIDIGetSource).filter {
        var offline: Int32 = 0
        MIDIObjectGetIntegerProperty($0, kMIDIPropertyOffline, &offline)
        return offline == 0
    }
}

func wallTime() -> Int64 {
    Int64(clock_gettime_nsec_np(CLOCK_REALTIME))
}

private let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private final class CaptureWriter {
    private enum Input {
        case opened(uid: Int32, time: Int64)
        case closed(reason: String, time: Int64)
        case packet(bytes: [UInt8], time: Int64)
    }

    private let store: Store
    private let queue = DispatchQueue(label: "piano.sqlite")
    private let lock = NSLock()
    private var pending: [Input] = []
    private var byteCount = 0
    private var activeToken: Int?
    private var decoder = Decoder()

    init(store: Store) { self.store = store }

    // Called with the lock held. At most one delayed drain is scheduled per batch.
    private func push(_ input: Input, bytes: Int = 0) {
        guard pending.count < 8_192, byteCount + bytes <= 4 * 1_024 * 1_024 else {
            exitWithError("MIDI queue overflow; capture interrupted")
        }
        if pending.isEmpty {
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) { self.drain() }
        }
        pending.append(input)
        byteCount += bytes
    }

    func opened(_ token: Int, uid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        activeToken = token
        push(.opened(uid: uid, time: wallTime()))
    }

    func closed(_ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard activeToken != nil else { return }
        activeToken = nil
        push(.closed(reason: reason, time: wallTime()))
    }

    func receive(_ list: UnsafePointer<MIDIPacketList>, token: Int) {
        let host = mach_absolute_time()
        let wall = wallTime()
        let firstOffset = MemoryLayout<MIDIPacketList>.offset(of: \MIDIPacketList.packet)!
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
        var packet = UnsafeRawPointer(list).advanced(by: firstOffset).assumingMemoryBound(to: MIDIPacket.self)
        lock.lock()
        defer { lock.unlock() }
        // Core MIDI can deliver a late packet from a closed connection.
        guard token == activeToken else { return }
        for _ in 0..<list.pointee.numPackets {
            let data = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
            let bytes = UnsafeBufferPointer(start: data, count: Int(packet.pointee.length))
            if bytes.contains(where: { !Decoder.isClockOrActiveSensing($0) }) {
                let stamp = packet.pointee.timeStamp
                let delta = stamp == 0 ? 0 : Int64(stamp) - Int64(host)
                let time = wall + Int64(Double(delta) * Double(timebase.numer) / Double(timebase.denom))
                push(.packet(bytes: Array(bytes), time: time), bytes: bytes.count)
            }
            packet = UnsafePointer(MIDIPacketNext(packet))
        }
    }

    private func drain() {
        lock.lock()
        let batch = pending
        pending = []
        byteCount = 0
        lock.unlock()
        guard !batch.isEmpty else { return }
        do {
            try store.transaction {
                for input in batch {
                    switch input {
                    case let .opened(uid, time):
                        decoder = Decoder()
                        try store.openConnection(uid: uid, at: time)
                    case let .closed(reason, time):
                        try store.closeConnection(at: time, reason: reason)
                    case let .packet(bytes, time):
                        try decoder.consume(bytes, time: time, emit: store.append)
                    }
                }
            }
        } catch {
            exitWithError("SQLite/MIDI writer stopped: " + error.localizedDescription)
        }
    }

    func finish() { queue.sync { drain() } }
}
