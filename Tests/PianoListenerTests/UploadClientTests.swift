import Foundation
import XCTest
@testable import PianoListener

final class UploadClientTests: XCTestCase {
    func testUploadRequiresMatchingAcknowledgement() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IngestResponse.self]
        let client = try UploadClient(project: "abcdefghijklmnopqrst", configuration: configuration)
        let payload = Data("{}".utf8)

        try await client.upload(token: "test-token", payload: payload, eventCount: 2)
        do {
            try await client.upload(token: "test-token", payload: payload, eventCount: 3)
            XCTFail("Expected a mismatched acknowledgement to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The server did not acknowledge the batch.")
        }

        do {
            try await client.upload(token: "unavailable", payload: payload, eventCount: 2)
            XCTFail("Expected HTTP 503 to fail")
        } catch let error as UploadHTTPError {
            XCTAssertEqual(error.status, 503)
        }
    }

    private final class IngestResponse: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            XCTAssertEqual(request.url?.absoluteString, "https://abcdefghijklmnopqrst.supabase.co/functions/v1/midi-ingest")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            XCTAssertTrue(authorization == "Bearer test-token" || authorization == "Bearer unavailable")
            let status = authorization == "Bearer test-token" ? 200 : 503
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"received":2}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}
