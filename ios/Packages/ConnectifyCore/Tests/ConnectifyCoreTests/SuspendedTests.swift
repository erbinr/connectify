import XCTest
@testable import ConnectifyCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A suspended account can do one thing: delete itself.
final class SuspendedTests: XCTestCase {
    private struct Refusing: HTTPTransport {
        var body: String

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let deleting = request.httpMethod == "DELETE" && request.value(forHTTPHeaderField: "Authorization") == "Bearer pase"
            let answer = HTTPURLResponse(url: request.url!, statusCode: deleting ? 200 : 403, httpVersion: nil, headerFields: nil)!
            return (Data((deleting ? #"{"ok":true}"# : body).utf8), answer)
        }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var now: Int { lock.withLock { value } }
    }

    private func client(_ body: String, _ told: Count) -> APIClient {
        let api = APIClient(baseURL: URL(string: "https://connectify.test")!, sessions: SessionStore(secrets: MemorySecretStore()), http: Refusing(body: body))
        api.whenSuspended { told.add() }
        return api
    }

    func testSigningInBringsASessionToDeleteTheAccount() async throws {
        let told = Count()
        let api = client(#"{"error":"Suspendida.","code":"suspended","token":"pase","expiresIn":3600}"#, told)
        do {
            _ = try await api.signInForDevelopment(subject: "alguien")
            XCTFail("a suspended account got in")
        } catch let error as APIError {
            XCTAssertTrue(error.isSuspended)
        }
        XCTAssertEqual(told.now, 1)
        XCTAssertTrue(api.isSignedIn)
        try await api.deleteAccount()
        XCTAssertFalse(api.isSignedIn)
    }

    func testAnOpenSessionStaysToDeleteTheAccount() async throws {
        let told = Count()
        let api = client(#"{"error":"Suspendida.","code":"suspended"}"#, told)
        try api.sessions.save(token: "pase", expiresIn: 3600)
        _ = try? await api.me()
        XCTAssertEqual(told.now, 1)
        XCTAssertTrue(api.isSignedIn)
    }

    func testARefusalWithoutASessionSignsNobodyIn() async throws {
        let told = Count()
        let api = client(#"{"error":"No puedes.","code":"signup_blocked"}"#, told)
        _ = try? await api.signInForDevelopment(subject: "alguien")
        XCTAssertEqual(told.now, 0)
        XCTAssertFalse(api.isSignedIn)
    }
}
