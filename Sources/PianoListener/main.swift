import Foundation
import Darwin

do {
    var device = "Portable Grand Port1"
    var db = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PianoListener/practice.sqlite3")
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let option = args.next() {
        switch option {
        case "--list":
            sources().forEach { print(sourceName($0)) }
            exit(0)
        case "--device":
            guard let name = args.next() else { throw Failure("--device needs a port name") }
            device = name
        case "--db":
            guard let path = args.next() else { throw Failure("--db needs a file path") }
            db = URL(fileURLWithPath: path)
        case "--help":
            print("piano-listener [--list] [--device NAME] [--db PATH]")
            exit(0)
        default: throw Failure("Unknown option " + option)
        }
    }
    try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
    let capture = try Capture(device: device, store: Store(path: db.path, device: device))
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { capture.stop(); exit(0) }
        source.resume()
        return source
    }
    try capture.start()
    withExtendedLifetime(signals) { CFRunLoopRun() }
} catch { fatalCapture(error.localizedDescription) }
