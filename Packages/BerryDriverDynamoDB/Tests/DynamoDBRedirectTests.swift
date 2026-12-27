import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDB redirects")
struct DynamoDBRedirectTests {
    @Test("A redirect fails the request and never reaches the redirect target")
    func redirectRefused() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let elsewhere = "elsewhere-\(UUID().uuidString)".lowercased()
        let urlSession = RedirectingStubURLProtocol.session(
            redirecting: host, to: try #require(URL(string: "http://\(elsewhere)/"))
        )
        defer { urlSession.invalidateAndCancel() }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: 8000, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let client = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: urlSession))

        do {
            _ = try await client.listTables()
            Issue.record("expected the redirect to be refused")
        } catch DriverError.connectionFailed(let message) {
            #expect(message == "Refused HTTP 302 redirect from DynamoDB")
        }
        #expect(RedirectingStubURLProtocol.requests(to: elsewhere).isEmpty)
    }

    @Test("An answer above the limit fails the request with a reason")
    func answerTooLong() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(String(repeating: " ", count: 1001)) }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let session = HTTPDriverSession(session: urlSession, answerLimit: 1000)
        let client = try DynamoDBHTTPClient(config: config, session: session)

        let error = await #expect(throws: DriverError.self) { try await client.listTables() }

        #expect(error?.errorDescription?.contains("256") == true, "\(String(describing: error))")
    }
}
