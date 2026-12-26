import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

/// The `Host` URLSession puts on the wire, read from a loopback socket.
/// Apple lists `Host` among the headers URLSession may ignore or overwrite
/// (https://developer.apple.com/documentation/foundation/nsurlrequest#Reserved-HTTP-headers),
/// and the stubbed URLProtocol tests only see the request as the client
/// built it. If URLSession ever dropped the header, the signature would no
/// longer cover the `Host` the server receives, and this test would fail.
@Suite("DynamoDB Host header on the wire through a tunnel")
struct DynamoDBTunnelHostWireTests {
    @Test func theSignedHostIsTheHostOnTheWire() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"TableNames":[]}"#) }
        defer { server.stop() }
        let profile = ConnectionConfig(
            driver: .dynamodb, name: "test", host: "db.example.test", port: 8000, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let client = try DynamoDBHTTPClient(config: profile.replacingEndpoint(host: "127.0.0.1", port: server.port))
        _ = try await within { try await client.listTables() }

        let lines = try #require(server.requests.first).head.components(separatedBy: "\r\n")
        let hosts = lines.filter { $0.lowercased().hasPrefix("host:") }
        #expect(hosts == ["Host: db.example.test:8000"])
        let authorization = try #require(lines.first { $0.lowercased().hasPrefix("authorization:") })
        #expect(authorization.contains("SignedHeaders=content-type;host;"))
    }
}
