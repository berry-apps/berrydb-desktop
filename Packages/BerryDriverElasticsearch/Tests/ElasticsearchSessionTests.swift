import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverKit
@testable import BerryDriverElasticsearch

@Suite("Elasticsearch connection session")
struct ElasticsearchSessionTests {
    /// Nothing listens on port 9 here, so the request fails with an error;
    /// a session invalidated on close would instead raise an Objective-C
    /// exception that ends the process.
    @Test("A request after close fails with an error")
    func requestAfterClose() async throws {
        let config = ConnectionConfig(driver: .elasticsearch, name: "es", host: "127.0.0.1", port: 9, tlsMode: .disable)
        let connection = try ElasticsearchConnection(config: config)
        let introspector = connection.introspector
        await connection.close()
        await #expect(throws: (any Error).self) { try await introspector.collections() }
    }

    @Test("Through an SSH tunnel with TLS the session checks the profile's host")
    func tunneledSessionChecksProfileHost() async throws {
        let profile = ConnectionConfig(driver: .elasticsearch, name: "es", host: "search.example.test", port: 443, tlsMode: .verifyFull)
        let tunneled = try ElasticsearchConnection(config: profile.replacingEndpoint(host: "127.0.0.1", port: 6000))
        let delegate = try #require(await tunneled.client.session.urlSession.delegate as? TunnelServerTrustDelegate)
        #expect(delegate.serverName == "search.example.test")
        let direct = try ElasticsearchConnection(config: profile)
        #expect(await direct.client.session.urlSession.delegate == nil)
    }
}
