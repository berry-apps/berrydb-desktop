import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB
@testable import BerryDriverKit

@Suite("DynamoDB client session certificate check")
struct DynamoDBSessionTests {
    private func config(host: String?, caCertPath: String?) -> ConnectionConfig {
        ConnectionConfig(
            driver: .dynamodb, name: "ddb", host: host, port: 443, tlsMode: .verifyFull, caCertPath: caCertPath,
            awsAccessKeyID: "AKIDEXAMPLE", awsSecretAccessKey: "secret", awsRegion: "eu-west-1"
        )
    }

    @Test("The profile's CA file is the only trust anchor, direct and through a tunnel", arguments: [false, true])
    func caFileIsTheOnlyAnchor(throughTunnel: Bool) throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let profile = config(host: "dynamo.example.test", caCertPath: ca.caPath)
        let client = try DynamoDBHTTPClient(config: throughTunnel ? profile.replacingEndpoint(host: "127.0.0.1", port: 6000) : profile)
        let delegate = try #require(client.session.urlSession.delegate as? ServerTrustDelegate)
        #expect(delegate.host == (throughTunnel ? "127.0.0.1" : "dynamo.example.test"))
        #expect(delegate.trust.serverName == "dynamo.example.test")
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:dynamo.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:dynamo.example.test")
        let loopback = try ca.issue("loopback", subjectAltName: "IP:127.0.0.1")
        func accepts(_ path: String) throws -> Bool {
            delegate.trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: path, dialedHost: delegate.host))
        }
        #expect(try accepts(leaf.certPath))
        #expect(try !accepts(foreign.certPath))
        #expect(try !accepts(loopback.certPath))
    }

    /// With no host the client derives the AWS endpoint from the region; a
    /// CA file there is checked for that endpoint like any other, so a
    /// private CA that did not issue the AWS certificate fails the connection.
    @Test("A CA file applies to the endpoint derived from the region")
    func regionEndpointUsesCAFile() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let client = try DynamoDBHTTPClient(config: config(host: nil, caCertPath: ca.caPath))
        let delegate = try #require(client.session.urlSession.delegate as? ServerTrustDelegate)
        #expect(delegate.host == "dynamodb.eu-west-1.amazonaws.com")
        #expect(delegate.port == 443)
        #expect(delegate.trust.serverName == "dynamodb.eu-west-1.amazonaws.com")
        #expect(delegate.trust.anchors?.count == 1)
        #expect(try DynamoDBHTTPClient(config: config(host: nil, caCertPath: nil)).session.urlSession.delegate == nil)
    }
}
