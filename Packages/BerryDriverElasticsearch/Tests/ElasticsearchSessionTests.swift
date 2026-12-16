import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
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
        let delegate = try #require(await tunneled.client.session.urlSession.delegate as? ServerTrustDelegate)
        #expect(delegate.trust.serverName == "search.example.test")
        #expect(delegate.host == "127.0.0.1")
        #expect(delegate.port == 6000)
        let direct = try ElasticsearchConnection(config: profile)
        #expect(await direct.client.session.urlSession.delegate == nil)
    }

    @Test("The profile's CA file is the only trust anchor, direct and through a tunnel", arguments: [false, true])
    func caFileIsTheOnlyAnchor(throughTunnel: Bool) async throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let profile = ConnectionConfig(
            driver: .elasticsearch, name: "es", host: "search.example.test", port: 443, tlsMode: .verifyFull, caCertPath: ca.caPath
        )
        let connection = try ElasticsearchConnection(config: throughTunnel ? profile.replacingEndpoint(host: "127.0.0.1", port: 6000) : profile)
        let delegate = try #require(await connection.client.session.urlSession.delegate as? ServerTrustDelegate)
        #expect(delegate.host == (throughTunnel ? "127.0.0.1" : "search.example.test"))
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:search.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:search.example.test")
        let loopback = try ca.issue("loopback", subjectAltName: "IP:127.0.0.1")
        func accepts(_ path: String) throws -> Bool {
            delegate.trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: path, dialedHost: delegate.host))
        }
        #expect(try accepts(leaf.certPath))
        #expect(try !accepts(foreign.certPath))
        #expect(try !accepts(loopback.certPath))
    }
}
