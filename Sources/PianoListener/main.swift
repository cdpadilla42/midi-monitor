import Foundation
import Darwin

do {
    var device = "Portable Grand Port1"
    var db = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PianoListener/practice.sqlite3")
    var syncProject: String?
    var syncFromSession: Int64 = 1
    var liveSync = false
    var syncScript = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        .appendingPathComponent("sync-session.py")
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
        case "--sync-project":
            guard let project = args.next(), project.utf8.count == 20,
                  project.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }) else {
                throw Failure("--sync-project needs a 20-character Supabase project reference")
            }
            syncProject = project
        case "--sync-from-session":
            guard let value = args.next(), let id = Int64(value), id > 0 else {
                throw Failure("--sync-from-session needs a positive session ID")
            }
            syncFromSession = id
        case "--sync-live":
            liveSync = true
        case "--sync-script":
            guard let path = args.next() else { throw Failure("--sync-script needs a file path") }
            syncScript = URL(fileURLWithPath: path)
        case "--help":
            print("piano-listener [--list] [--device NAME] [--db PATH] [--sync-project REF [--sync-from-session ID] [--sync-script PATH] [--sync-live]]")
            exit(0)
        default: throw Failure("Unknown option " + option)
        }
    }
    try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
    let capture = try Capture(device: device, store: Store(path: db.path, device: device))
    let sync = syncProject.map {
        SyncScheduler(script: syncScript, database: db, project: $0,
                      firstSession: syncFromSession, includeActive: liveSync)
    }
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            sync?.stop()
            capture.stop()
            exit(0)
        }
        source.resume()
        return source
    }
    try capture.start()
    sync?.start()
    withExtendedLifetime(signals) { CFRunLoopRun() }
} catch { fatalCapture(error.localizedDescription) }
