import Darwin
import Foundation

struct UploadHTTPError: LocalizedError {
    let status: Int
    var errorDescription: String? { "HTTP \(status)." }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class UploadClient {
    private struct Acknowledgement: Decodable {
        let received: Int
    }

    private let session: URLSession
    private let endpoint: URL

    init(project: String, configuration: URLSessionConfiguration = .ephemeral) throws {
        guard isProjectReference(project),
              let url = URL(string: "https://\(project).supabase.co/functions/v1/midi-ingest") else {
            throw Failure("Invalid Supabase project reference")
        }
        endpoint = url
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func upload(token: String, payload: Data, eventCount: Int) async throws {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (body, response) = try await session.upload(for: request, from: payload)
        guard let response = response as? HTTPURLResponse else {
            throw Failure("The server did not return an HTTP response.")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw UploadHTTPError(status: response.statusCode)
        }
        let acknowledgement = try? JSONDecoder().decode(Acknowledgement.self, from: body)
        guard acknowledgement?.received == eventCount else {
            throw Failure("The server did not acknowledge the batch.")
        }
    }
}

enum UploadToken {
    static func read(project: String, allowPrompt: Bool) throws -> String {
        let process = Process()
        let output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "PianoListener MIDI upload", "-a", project, "-w"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + .seconds(15)) == .success else {
            process.terminate()
            throw Failure("Keychain lookup timed out.")
        }

        let token: String
        if process.terminationStatus == 0 {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if allowPrompt {
            var buffer = [CChar](repeating: 0, count: 128)
            guard readpassphrase("MIDI upload token: ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
                throw Failure("The MIDI upload token is unavailable in Keychain or an interactive terminal.")
            }
            token = String(cString: buffer)
        } else {
            throw Failure("The MIDI upload token is unavailable in Keychain.")
        }

        guard token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure("The upload token must be 64 lowercase hexadecimal characters.")
        }
        return token
    }
}
