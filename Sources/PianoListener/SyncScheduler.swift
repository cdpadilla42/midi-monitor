import Foundation

final class SyncScheduler {
    private let timer: DispatchSourceTimer
    private let queue = DispatchQueue(label: "piano.sync")
    private let script: URL
    private let arguments: [String]
    private var uploader: Process?

    init(script: URL, database: URL, project: String, firstSession: Int64, includeActive: Bool) {
        self.script = script
        self.arguments = [
            "--automatic", "--db", database.path, "--project-ref", project,
            "--from-session", String(firstSession)
        ] + (includeActive ? ["--include-active"] : [])
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.runUpload() }
        timer.activate()
    }

    func start() {
        timer.schedule(deadline: .now(), repeating: .seconds(60), leeway: .seconds(5))
    }

    private func runUpload() {
        guard uploader?.isRunning != true else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.standardError
        do {
            try process.run()
            uploader = process
        } catch {
            fputs("Could not start practice sync: \(error.localizedDescription)\n", stderr)
        }
    }

    func stop() {
        queue.sync {
            timer.cancel()
            if let uploader, uploader.isRunning { uploader.terminate() }
        }
    }
}
