import Foundation

enum SyncCommand {
    private static let help = """
        piano-listener sync --session ID [--db PATH] [--project-ref REF] [--dry-run]
        piano-listener sync --automatic --project-ref REF [--db PATH] [--from-session ID] [--include-active] [--dry-run]
        """

    private struct Options {
        var database = defaultDatabase
        var sessionID: Int64?
        var automatic = false
        var firstSession: Int64 = 1
        var includeActive = false
        var project: String?
        var dryRun = false

        init(_ arguments: ArraySlice<String>) throws {
            var arguments = arguments
            while let option = arguments.popFirst() {
                switch option {
                case "--db":
                    let path = try arguments.value(for: option) as NSString
                    database = URL(fileURLWithPath: path.expandingTildeInPath)
                case "--session": sessionID = try arguments.sessionID(for: option)
                case "--from-session": firstSession = try arguments.sessionID(for: option)
                case "--automatic": automatic = true
                case "--include-active": includeActive = true
                case "--project-ref": project = try arguments.value(for: option)
                case "--dry-run": dryRun = true
                default: throw Failure("Unknown sync option " + option)
                }
            }

            guard automatic != (sessionID != nil) else { throw Failure("Specify either --session or --automatic") }
            guard automatic || !includeActive else { throw Failure("--include-active requires --automatic") }
            database = database.resolvingSymlinksInPath()
        }

        func projectForUpload() throws -> String {
            guard let project, isProjectReference(project) else {
                throw Failure("--project-ref needs a 20-character Supabase project reference")
            }
            return project
        }

        func selection() throws -> PracticeSync.Selection {
            if let sessionID { return .one(sessionID: sessionID) }
            return .automatic(
                project: try projectForUpload(), firstSession: firstSession, includeActive: includeActive
            )
        }
    }

    static func run(_ arguments: ArraySlice<String>) async throws {
        if arguments.contains("--help") || arguments.contains("-h") {
            print(help)
            return
        }

        let options = try Options(arguments)
        let sync = try PracticeSync(database: options.database, selection: options.selection())
        if options.dryRun {
            try await sync.run()
            return
        }

        let project = try options.projectForUpload()
        let client = try UploadClient(project: project)
        var token: String?
        try await sync.run(upload: { batch in
            let currentToken = try token ?? UploadToken.read(project: project, allowPrompt: !options.automatic)
            token = currentToken
            try await client.upload(token: currentToken, payload: batch.payload, eventCount: batch.eventCount)
        })
    }
}

func isProjectReference(_ value: String) -> Bool {
    value.utf8.count == 20 && value.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
}
