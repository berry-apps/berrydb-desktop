import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch requests on a connection the server closes")
struct ElasticsearchLostConnectionTests {
    private static let answer = #"{"indices":[],"_id":"1","hits":{"hits":[{"_id":"1","_source":{}}]}}"#

    /// A connection that has one open socket to `server`.
    private func connection(to server: LoopbackHTTPStub) async throws -> ElasticsearchConnection {
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        _ = try await within { try await connection.listCollections() }
        return connection
    }

    @Test("A search is a POST that only reads, so it is sent once more")
    func searchIsSentOnceMore() async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)

        let found = try await within {
            var count = 0
            for try await event in connection.query(.esSearch(index: "i", query: .null, from: 0, size: 10)) {
                if case .items(let documents) = event { count += documents.count }
            }
            return count
        }

        #expect(found == 1)
        #expect(server.requests(to: "/_search").last?.connection == 2)
    }

    @Test("Writes to a known document are sent once more", arguments: [
        DataSourceChangeSet.insert(collection: "i", document: .object([("_id", .string("1")), ("a", .int(1))])),
        .update(collection: "i", id: .string("1"), patch: .object([("a", .int(1))])),
        .delete(collection: "i", id: .string("1")),
    ])
    func writeToAKnownDocument(change: DataSourceChangeSet) async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)

        _ = try await within { try await connection.write(change) }

        #expect(server.requests(to: "/i/").last?.connection == 2)
    }

    /// Sent again, the insert would add a second document under another id,
    /// and the deletes would take what was written in between.
    @Test("Other writes are sent once and say that their outcome is unknown", arguments: [
        DataSourceChangeSet.insert(collection: "i", document: .object([("a", .int(1))])),
        .deleteByFilter(collection: "i", filter: .object([]), multi: true),
        .dropCollection(collection: "i"),
    ])
    func otherWrites(change: DataSourceChangeSet) async throws {
        let server = try LoopbackHTTPStub { $0.line.contains(" /i") ? .close : .answer(Self.answer) }
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            _ = try await within { try await connection.write(change) }
            Issue.record("expected an error")
        } catch DataSourceError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        #expect(server.requests(to: " /i").count == 1)
    }

    /// A document without an id is never taken for all documents.
    @Test(arguments: [BerryDocument.null, .string(""), .object([])])
    func deleteWithoutAnIDSendsNothing(_ empty: BerryDocument) async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)
        do {
            _ = try await within { try await connection.write(.delete(collection: "i", id: empty)) }
            Issue.record("expected an error")
        } catch DataSourceError.deleteWithoutID {}
        #expect(server.requests(to: " /i").isEmpty)
    }
}
