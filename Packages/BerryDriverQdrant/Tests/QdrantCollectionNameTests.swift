import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

/// The name of a collection is one part of the path of each request.
@Suite("Qdrant collection names in requests")
struct QdrantCollectionNameTests {
    private static let answer = #"{"result":{"points":[]},"status":"ok"}"#

    private func makeClient(of server: LoopbackHTTPStub) throws -> QdrantHTTPClient {
        try QdrantHTTPClient(config: ConnectionConfig(
            driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
    }

    /// Every request of the client that has a collection in its path.
    private func requests(_ name: String, _ client: QdrantHTTPClient) -> [@Sendable () async throws -> Void] {
        [
            { try await client.createCollection(name: name, vectorSize: 2, distance: "Dot") },
            { try await client.dropCollection(name: name) },
            { _ = try await client.definition(name: name) },
            { _ = try await client.collectionInfo(name: name) },
            { try await client.createPayloadIndex(collection: name, field: "f", schema: .string("keyword")) },
            { _ = try await client.search(collection: name, vector: [1, 2], filter: nil, topK: 1, scoreThreshold: nil) },
            { _ = try await client.scroll(collection: name, filter: nil, pageToken: nil, limit: 1, withVector: false) },
            { try await client.upsertPoint(collection: name, id: 1, vector: [1, 2], payload: nil) },
            { try await client.setPayload(collection: name, id: 1, payload: ["a": 1]) },
            { try await client.updateVectors(collection: name, id: 1, vector: [1, 2]) },
            {
                try await client.changePoint(
                    collection: name, id: 1, vector: nil, removedVectors: [], payload: ["a": 1], removedPayload: [])
            },
            { try await client.deleteByIDs(collection: name, ids: [1]) },
            { try await client.deleteByFilter(collection: name, filter: [:]) },
            { _ = try await client.vectorFields(of: name) },
            { _ = try await client.points([], withVectors: false, in: name) },
        ]
    }

    @Test(arguments: ["", ".", "..", "a/b", "../aliases", "docs/points", "a\\b", "a\nb", "a\u{0}", "a\u{7F}"])
    func aNameThatIsNotOnePartOfAPathIsNotSent(name: String) async throws {
        let server = try LoopbackHTTPStub { _ in .answer(Self.answer) }
        defer { server.stop() }
        for (index, request) in requests(name, try makeClient(of: server)).enumerated() {
            do {
                try await within { try await request() }
                Issue.record("request \(index) was sent")
            } catch DataSourceError.queryFailed(let message) {
                #expect(message == QueryRefusal.noCollectionName(name).message, "request \(index)")
            }
        }
        #expect(server.requests.isEmpty)
    }

    @Test(arguments: [
        ("docs", "docs"), ("my docs", "my%20docs"), ("100%", "100%25"), ("a%2Fb", "a%252Fb"), ("a?b#c", "a%3Fb%23c"),
        ("tài", "t%C3%A0i"), ("..a", "..a"),
    ])
    func anyOtherNameReachesItsCollection(name: String, path: String) async throws {
        let server = try LoopbackHTTPStub { _ in .answer(Self.answer) }
        defer { server.stop() }
        let client = try makeClient(of: server)
        _ = try await within { try await client.scroll(collection: name, filter: nil, pageToken: nil, limit: 1, withVector: false) }
        #expect(server.requests.map(\.line) == ["POST /collections/\(path)/points/scroll HTTP/1.1"])
        #expect(QueryRefusal.isOnePathPart(name))
    }
}
