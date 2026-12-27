import BerryDriverTestKit
import BerryLicense
import Foundation
import Testing

@testable import BerryAI

/// The requests of the assistant carry the account's token, the conversation
/// and results of queries. On sockets, because what URLSession sends again
/// after a 307 shows only there.
@Suite("Requests of the assistant to the BerryDB service")
struct AIServiceRequestTests {
    private static func url(_ server: LoopbackHTTPStub) -> URL {
        URL(string: "http://127.0.0.1:\(server.port)")!
    }

    @Test func aRedirectToAnotherServerIsAnErrorForEveryKindOfRequest() async throws {
        let other = try LoopbackHTTPStub { _ in .answer("{}") }
        defer { other.stop() }
        let target = Self.url(other).absoluteString
        let service = try LoopbackHTTPStub { _ in .answer("", status: 307, headers: ["Location": target]) }
        defer { service.stop() }
        let client = AIClient(baseURL: Self.url(service), token: { "token" })
        defer { client.invalidateSession() }

        await #expect(throws: ServiceRequestError.redirected) {
            _ = try await client.createThread(dialect: "sqlite", schemaDigest: "digest")
        }
        await #expect(throws: ServiceRequestError.redirected) {
            for try await _ in client.postMessage(threadID: "thread-1", text: "a question", tools: []) {}
        }
        #expect(await client.embed(text: "orders").isEmpty)
        #expect(service.requests.count == 3)
        #expect(other.requests.isEmpty)
    }

    /// The service answers 401 to a request without a token, and signing in
    /// again can then bring one.
    @Test func withoutATokenNoHeaderIsSent() async throws {
        let service = try LoopbackHTTPStub { _ in .answer("{}", status: 401) }
        defer { service.stop() }
        let client = AIClient(baseURL: Self.url(service), token: { nil })
        defer { client.invalidateSession() }

        await #expect(throws: AITransportError.notAuthorized) {
            _ = try await client.createThread(dialect: "sqlite", schemaDigest: "digest")
        }
        #expect(service.requests.count == 2)
        #expect(!service.requests.contains { $0.head.lowercased().contains("authorization:") })
    }

    @Test func withoutAnAddressNothingIsSent() async {
        let client = AIClient(baseURL: nil, token: { "token" })
        defer { client.invalidateSession() }
        await #expect(throws: ServiceRequestError.noAddress) {
            _ = try await client.createThread(dialect: "sqlite", schemaDigest: "digest")
        }
    }
}
