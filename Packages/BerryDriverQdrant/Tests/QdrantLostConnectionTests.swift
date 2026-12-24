import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

/// Qdrant closes a connection that was idle for 5 seconds
/// (https://github.com/qdrant/qdrant/blob/v1.20.4/config/config.yaml#L403-L405),
/// so the first request after a pause can meet the close.
@Suite("Qdrant requests on a connection the server closes")
struct QdrantLostConnectionTests {
    private static let answer = #"{"result":{"collections":[],"points":[{"id":1,"payload":{}}]},"status":"ok"}"#
    private let point = DataSourceChangeSet.insert(
        collection: "c", document: .object([("id", .int(1)), ("vector", .vector([1, 2]))])
    )

    /// A connection that has one open socket to `server`.
    private func connection(to server: LoopbackHTTPStub) async throws -> QdrantConnection {
        let connection = try QdrantConnection(config: ConnectionConfig(
            driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        _ = try await within { try await connection.listCollections() }
        return connection
    }

    private func scroll(_ connection: QdrantConnection) async throws -> Int {
        try await within {
            var count = 0
            for try await event in connection.query(.qdrantScroll(collection: "c", filter: nil, pageToken: nil)) {
                if case .items(let points) = event { count += points.count }
            }
            return count
        }
    }

    @Test("A read is sent once more, on a new connection")
    func readIsSentOnceMore() async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)

        #expect(try await scroll(connection) == 1)
        #expect(server.requests(to: "/points/scroll").map(\.connection) == [1, 2])
    }

    @Test("An upsert is sent once more with the same id")
    func upsertIsSentOnceMore() async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)
        let withoutID = DataSourceChangeSet.insert(collection: "c", document: .object([("vector", .vector([1, 2]))]))

        _ = try await within { try await connection.write(withoutID) }

        let sent = server.requests(to: "/points?")
        #expect(sent.map(\.connection) == [1, 2])
        #expect(sent.allSatisfy { $0.line.contains("wait=true") })
        #expect(sent.first?.body == sent.last?.body)
    }

    @Test("A write that gets no answer twice says that its outcome is unknown")
    func writeWithoutAnswer() async throws {
        let server = try LoopbackHTTPStub { $0.line.hasPrefix("GET") ? .answer(Self.answer) : .close }
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            _ = try await within { try await connection.write(point) }
            Issue.record("expected an error")
        } catch DataSourceError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        #expect(server.requests(to: "/points?").count == 2)
    }

    /// The refusal can be about the collection that the first request made.
    @Test("A collection whose second request is refused is not reported as refused")
    func createRefusedTheSecondTime() async throws {
        let server = try LoopbackHTTPStub { request in
            if request.line.hasPrefix("GET") { return .answer(Self.answer) }
            return request.turn == 1
                ? .answer(#"{"status":{"error":"Collection `c` already exists!"}}"#, status: 409) : .close
        }
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            try await within {
                try await connection.createCollection(CollectionRef(name: "c"), options: .object([("vectorSize", .int(2))]))
            }
            Issue.record("expected an error")
        } catch DataSourceError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
    }

    @Test("Stop ends the second request")
    func stopDuringTheSecondRequest() async throws {
        let server = try LoopbackHTTPStub { request in
            if request.line.hasPrefix("GET") { return .answer(Self.answer) }
            return request.turn == 1 ? .hold : .close
        }
        defer { server.stop() }
        let connection = try await connection(to: server)

        let read = Task { try await scroll(connection) }
        try await server.waitForRequests(2, to: "/points/scroll")
        connection.cancelCurrentQuery()

        do {
            _ = try await read.value
            Issue.record("expected the read to be cancelled")
        } catch DataSourceError.cancelled {}
        #expect(server.requests(to: "/points/scroll").count == 2)
    }
}
