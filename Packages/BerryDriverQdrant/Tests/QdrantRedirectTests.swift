import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

@Suite("Qdrant redirects")
struct QdrantRedirectTests {
    @Test("A redirect fails the request and never reaches the redirect target")
    func redirectRefused() async throws {
        let host = "qdrant-\(UUID().uuidString)".lowercased()
        let elsewhere = "elsewhere-\(UUID().uuidString)".lowercased()
        let urlSession = RedirectingStubURLProtocol.session(
            redirecting: host, to: try #require(URL(string: "http://\(elsewhere)/collections"))
        )
        defer { urlSession.invalidateAndCancel() }
        let config = ConnectionConfig(driver: .qdrant, name: "test", host: host, port: 6333, password: "test-key", tlsMode: .disable)
        let client = try QdrantHTTPClient(config: config, session: HTTPDriverSession(session: urlSession))

        do {
            _ = try await client.listCollections()
            Issue.record("expected the redirect to be refused")
        } catch DataSourceError.connectionFailed(let message) {
            #expect(message == "Refused HTTP 302 redirect from Qdrant")
        }
        #expect(RedirectingStubURLProtocol.requests(to: elsewhere).isEmpty)
    }

    @Test("An answer above the limit fails the request with a reason")
    func answerTooLong() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(String(repeating: " ", count: 1001)) }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let config = ConnectionConfig(driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable)
        let session = HTTPDriverSession(session: urlSession, answerLimit: 1000)
        let client = try QdrantHTTPClient(config: config, session: session)

        let error = await #expect(throws: DataSourceError.self) { try await client.listCollections() }

        #expect(error?.errorDescription?.contains("256") == true, "\(String(describing: error))")
    }
}
