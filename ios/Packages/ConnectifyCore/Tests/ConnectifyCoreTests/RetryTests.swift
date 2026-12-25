import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ConnectifyCore

final class RetryTests: XCTestCase {
    /// Fails as many times as it is told and then answers.
    private actor Line: HTTPTransport {
        var failures: [URLError.Code]
        var calls = 0

        init(_ failures: [URLError.Code]) { self.failures = failures }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            calls += 1
            if !failures.isEmpty { throw URLError(failures.removeFirst()) }
            return (Data(#"{"messages":[],"more":false,"ok":true}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func client(_ line: Line) throws -> APIClient {
        let sessions = SessionStore(secrets: MemorySecretStore())
        try sessions.save(token: "t", expiresIn: 3600)
        return APIClient(baseURL: URL(string: "https://example.test")!, sessions: sessions, http: line)
    }

    func testAConnectionCutInTheBackgroundIsNotAnError() async throws {
        let line = Line([.networkConnectionLost, .notConnectedToInternet])
        _ = try await client(line).messages(in: "a")
        let calls = await line.calls
        XCTAssertEqual(calls, 3)
    }

    func testWithoutConnectionItGivesUpAndSaysSo() async throws {
        let line = Line(Array(repeating: .notConnectedToInternet, count: 9))
        do {
            _ = try await client(line).messages(in: "a")
            XCTFail("It had to fail")
        } catch let error as APIError {
            XCTAssertEqual(error, .network)
        }
        let calls = await line.calls
        XCTAssertEqual(calls, 3)
    }

    func testWhatCannotGoTwiceIsNotRepeated() async throws {
        let line = Line([.networkConnectionLost])
        do {
            _ = try await client(line).regeneratePin()
            XCTFail("It had to fail")
        } catch let error as APIError {
            XCTAssertEqual(error, .network)
        }
        let calls = await line.calls
        XCTAssertEqual(calls, 1)
    }

    func testASlowServerIsNotAskedAgain() async throws {
        let line = Line([.timedOut])
        do {
            _ = try await client(line).messages(in: "a")
            XCTFail("It had to fail")
        } catch let error as APIError {
            XCTAssertEqual(error, .timeout)
        }
        let calls = await line.calls
        XCTAssertEqual(calls, 1)
    }
}
