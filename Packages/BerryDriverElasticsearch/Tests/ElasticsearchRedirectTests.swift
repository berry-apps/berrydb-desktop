import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch redirects")
struct ElasticsearchRedirectTests {
    @Test("A redirect fails the request and never reaches the redirect target")
    func redirectRefused() async throws {
        let host = "es-\(UUID().uuidString)".lowercased()
        let elsewhere = "elsewhere-\(UUID().uuidString)".lowercased()
        let urlSession = RedirectingStubURLProtocol.session(
            redirecting: host, to: try #require(URL(string: "http://\(elsewhere)/_cat/indices"))
        )
        defer { urlSession.invalidateAndCancel() }
        let config = ConnectionConfig(driver: .elasticsearch, name: "test", host: host, port: 9200, password: "test-key", tlsMode: .disable)
        let client = try ElasticsearchHTTPClient(config: config, session: HTTPDriverSession(session: urlSession))

        do {
            _ = try await client.listIndices()
            Issue.record("expected the redirect to be refused")
        } catch DataSourceError.connectionFailed(let message) {
            #expect(message == "Refused HTTP 302 redirect from Elasticsearch")
        }
        #expect(RedirectingStubURLProtocol.requests(to: elsewhere).isEmpty)
    }
}
