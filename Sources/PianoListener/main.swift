import Darwin
import Foundation

struct ListenerCommand {
    static func run() {
        do {
            var arguments = CommandLine.arguments.dropFirst()
            switch arguments.first {
            case "sync":
                let syncArguments = arguments.dropFirst()
                Task {
                    do {
                        try await SyncCommand.run(syncArguments)
                        exit(0)
                    } catch {
                        exitWithError(error.localizedDescription)
                    }
                }
                dispatchMain()
            case "export-preview":
                arguments.removeFirst()
                try PracticePreview.export(arguments)
            default:
                try listen(arguments)
            }
        } catch {
            exitWithError(error.localizedDescription)
        }
    }

    private static func listen(_ arguments: ArraySlice<String>) throws {
        var arguments = arguments
        var device = "Portable Grand Port1"
        var database = defaultDatabase
        var project: String?
        var firstSession: Int64 = 1
        var liveSync = false

        while let option = arguments.popFirst() {
            switch option {
            case "--list":
                sources().forEach { print(sourceName($0)) }
                return
            case "--device": device = try arguments.value(for: option)
            case "--db": database = URL(fileURLWithPath: try arguments.value(for: option))
            case "--sync-project":
                let value = try arguments.value(for: option)
                guard isProjectReference(value) else {
                    throw Failure("--sync-project needs a 20-character Supabase project reference")
                }
                project = value
            case "--sync-from-session":
                firstSession = try arguments.sessionID(for: option)
            case "--sync-live": liveSync = true
            case "--help":
                print("""
                    piano-listener [--list] [--device NAME] [--db PATH]
                                   [--sync-project REF [--sync-from-session ID] [--sync-live]]
                    piano-listener sync --help
                    piano-listener export-preview --help
                    """)
                return
            default: throw Failure("Unknown option " + option)
            }
        }

        try FileManager.default.createDirectory(
            at: database.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let store = try Store(path: database.path, device: device)
        let capture = Capture(device: device, store: store)
        let scheduler = project.map {
            SyncScheduler(database: database, project: $0, firstSession: firstSession, includeActive: liveSync)
        }
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                scheduler?.stop()
                capture.stop()
                exit(0)
            }
            source.resume()
            return source
        }
        try capture.start()
        scheduler?.start()
        withExtendedLifetime(signals) { CFRunLoopRun() }
    }
}

let defaultDatabase = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/PianoListener/practice.sqlite3")

extension ArraySlice where Element == String {
    mutating func value(for option: String) throws -> String {
        guard let value = popFirst() else { throw Failure("\(option) needs a value") }
        return value
    }

    mutating func sessionID(for option: String) throws -> Int64 {
        guard let id = try Int64(value(for: option)), id > 0 else {
            throw Failure("\(option) needs a positive session ID")
        }
        return id
    }
}

func exitWithError(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

ListenerCommand.run()
