import CoreMIDI
import Foundation
import Darwin

func wallTime() -> Int64 {
    Int64(clock_gettime_nsec_np(CLOCK_REALTIME))
}

private let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private enum Input {
    case opened(Int32, Int64), closed(String, Int64), packet([UInt8], Int64)
}

private final class Writer {
    let store: Store
    private let queue = DispatchQueue(label: "piano.sqlite")
    private let lock = NSLock()
    private var pending: [Input] = []
    private var byteCount = 0
    private var token: Int?
    private var decoder = Decoder()

    init(store: Store) { self.store = store }

    // Called with the lock held. At most one delayed drain is scheduled per batch.
    private func push(_ input: Input, bytes: Int = 0) {
        guard pending.count < 8192 && byteCount + bytes <= 4_194_304 else {
            fatalCapture("MIDI queue overflow; capture interrupted")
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
        self.token = token
        push(.opened(uid, wallTime()))
    }

    func closed(_ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard token != nil else { return }
        token = nil
        push(.closed(reason, wallTime()))
    }

    func receive(_ list: UnsafePointer<MIDIPacketList>, token: Int) {
        let host = mach_absolute_time()
        let wall = wallTime()
        let firstOffset = MemoryLayout<MIDIPacketList>.offset(of: \MIDIPacketList.packet)!
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
        var packet = UnsafeRawPointer(list).advanced(by: firstOffset).assumingMemoryBound(to: MIDIPacket.self)
        lock.lock()
        defer { lock.unlock() }
        guard token == self.token else { return }
        for _ in 0..<list.pointee.numPackets {
            let data = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
            let bytes = UnsafeBufferPointer(start: data, count: Int(packet.pointee.length))
            if bytes.contains(where: { $0 != 0xfe && $0 != 0xf8 }) {
                let stamp = packet.pointee.timeStamp
                let delta = stamp == 0 ? 0 : Int64(stamp) - Int64(host)
                let time = wall + Int64(Double(delta) * Double(timebase.numer) / Double(timebase.denom))
                push(.packet(Array(bytes), time), bytes: bytes.count)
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
                    case let .closed(reason, time): try store.closeConnection(at: time, reason: reason)
                    case let .packet(bytes, time): try decoder.consume(bytes, time: time, emit: store.append)
                    }
                }
            }
        } catch { fatalCapture("SQLite/MIDI writer stopped: " + error.localizedDescription) }
    }

    func finish() { queue.sync { drain() } }
}

func fatalCapture(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

private func check(_ status: OSStatus, _ operation: String) throws {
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

final class Capture {
    private let device: String
    private let writer: Writer
    private var client: MIDIClientRef = 0
    private var port: MIDIPortRef = 0
    private var current: MIDIEndpointRef?
    private var generation = 0

    init(device: String, store: Store) { self.device = device; self.writer = Writer(store: store) }

    func start() throws {
        try check(MIDIClientCreateWithBlock("Piano Listener" as CFString, &client) { [weak self] notification in
            switch notification.pointee.messageID {
            case .msgSetupChanged, .msgObjectAdded, .msgObjectRemoved, .msgPropertyChanged:
                DispatchQueue.main.async { self?.refresh() }
            default: break
            }
        }, "Create client")
        try check(MIDIInputPortCreateWithBlock(client, "Piano input" as CFString, &port) { [writer] list, context in
            guard let context else { return }
            writer.receive(list, token: Int(bitPattern: context))
        }, "Create input port")
        refresh()
    }

    private func refresh() {
        let matches = sources().filter { sourceName($0) == device }
        let next = matches.count == 1 ? matches[0] : nil
        guard current != next else { return }
        if let current {
            MIDIPortDisconnectSource(port, current)
            writer.closed("disconnected")
        }
        current = nil
        guard let next else { return }
        var uid: Int32 = 0
        MIDIObjectGetIntegerProperty(next, kMIDIPropertyUniqueID, &uid)
        generation += 1
        writer.opened(generation, uid: uid)
        let status = MIDIPortConnectSource(port, next, UnsafeMutableRawPointer(bitPattern: generation))
        if status != noErr {
            writer.closed("connect_failed")
            writer.finish()
            fatalCapture("Connect failed (Core MIDI status \(status))")
        }
        current = next
    }

    func stop() {
        if let current { MIDIPortDisconnectSource(port, current) }
        writer.closed("shutdown")
        MIDIClientDispose(client)
        writer.finish()
    }
}
