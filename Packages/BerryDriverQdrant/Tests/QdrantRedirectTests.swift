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
}
