import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

/// Searches by every kind of vector on each server of
/// `QdrantTestServer.qdrantFamily`. The collections are written over the
/// REST API, so that a search is held against points the driver did not make.
@Suite("Qdrant vector queries on servers", .enabled(if: !QdrantTestServer.qdrantFamily.isEmpty))
struct QdrantVectorQueryServerTests {
    private static let uuid = "5c56c793-69f3-4fbf-87e6-c4bf54c28c26"

    private static let named = """
        {"vectors": {"title": {"size": 4, "distance": "Cosine"},
                     "pages": {"size": 2, "distance": "Cosine", "multivector_config": {"comparator": "max_sim"}},
                     "bytes": {"size": 2, "distance": "Dot", "datatype": "uint8"}},
         "sparse_vectors": {"words": {}}}
        """
    private static let namedPoints = """
        {"points": [
          {"id": 1, "payload": {"lang": "vi"}, "vector": {"title": [1, 0, 0, 0], "pages": [[1, 0.5], [0, 1]],
            "bytes": [255, 0], "words": {"indices": [1, 5], "values": [1, 0.5]}}},
          {"id": 2, "payload": {"lang": "en"}, "vector": {"title": [0.9, 0.1, 0, 0], "pages": [[0.5, 1]],
            "bytes": [200, 10], "words": {"indices": [1], "values": [0.5]}}},
          {"id": 18446744073709551615, "payload": {"lang": "vi"}, "vector": {"title": [0, 0, 1, 0], "pages": [[-1, -0.5]],
            "bytes": [0, 255], "words": {"indices": [4294967295], "values": [1]}}},
          {"id": "\(uuid)", "payload": {"lang": "vi"}, "vector": {"title": [0, 1, 0, 0]}}]}
        """

    private static func send(_ method: String, _ path: String, _ body: String?, to server: QdrantTestServer) async throws {
        let url = try #require(URL(string: "http://\(server.host):\(server.port)/collections/\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.map { Data($0.utf8) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        try #require(status == 200, "\(method) \(path): \(String(decoding: data, as: UTF8.self))")
    }

    private static func with(
        _ server: QdrantTestServer, _ definition: String, _ points: String,
        _ check: (QdrantConnection, String) async throws -> Void
    ) async throws {
        let name = "berry_vectors_\(UUID().uuidString.prefix(8))"
        try await send("PUT", name, definition, to: server)
        do {
            try await send("PUT", "\(name)/points?wait=true", points, to: server)
            let connection = try QdrantConnection(config: ConnectionConfig(
                driver: .qdrant, name: server.label, host: server.host, port: server.port, tlsMode: .disable
            ))
            try await check(connection, name)
            await connection.close()
        } catch {
            try? await send("DELETE", name, nil, to: server)
            throw error
        }
        try await send("DELETE", name, nil, to: server)
    }

    private static func documents(_ query: DataSourceQuery, on connection: QdrantConnection) async throws -> [BerryDocument] {
        var found: [BerryDocument] = []
        for try await event in connection.query(query) {
            if case .items(let batch) = event { found += batch }
        }
        return found
    }

    /// The ids of the points found, the nearest first.
    private static func ids(
        _ vector: VectorQuery, in name: String, on connection: QdrantConnection,
        filter: BerryDocument? = nil, top: Int = 10, threshold: Double? = nil
    ) async throws -> [PointID] {
        let query = DataSourceQuery.qdrantSearch(
            collection: name, vector: vector, filter: filter, topK: top, scoreThreshold: threshold
        )
        return try await documents(query, on: connection).compactMap { PointID($0["id"] ?? .null) }
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func everyKindOfVectorIsSearched(server: QdrantTestServer) async throws {
        try await Self.with(server, Self.named, Self.namedPoints) { connection, name async throws in
            #expect(try await connection.vectorFields(of: name) == [
                VectorField(name: "bytes", kind: .dense, size: 2, distance: "Dot", datatype: "uint8"),
                VectorField(name: "pages", kind: .multi, size: 2, distance: "Cosine"),
                VectorField(name: "title", kind: .dense, size: 4, distance: "Cosine"),
                VectorField(name: "words", kind: .sparse),
            ])
            let title = VectorQuery(.dense([1, 0, 0, 0]), using: "title")
            #expect(try await Self.ids(title, in: name, on: connection, top: 2) == [.number(1), .number(2)])
            let bytes = VectorQuery(.dense([255, 0]), using: "bytes")
            #expect(try await Self.ids(bytes, in: name, on: connection, top: 2) == [.number(1), .number(2)])
            let words = VectorQuery(.sparse(indices: [4_294_967_295], values: [1]), using: "words")
            #expect(try await Self.ids(words, in: name, on: connection) == [.number(.max)])
            let pages = VectorQuery(.multi([[1, 0.5]]), using: "pages")
            #expect(try await Self.ids(pages, in: name, on: connection, top: 1) == [.number(1)])
            // Two rows of whole numbers look like a sparse vector.
            let whole = VectorQuery(.multi([[-2, -1], [-4, -2]]), using: "pages")
            #expect(try await Self.ids(whole, in: name, on: connection, top: 1) == [.number(.max)])
            let row = VectorQuery(.dense([1, 0.5]), using: "pages")
            #expect(try await Self.ids(row, in: name, on: connection, top: 1) == [.number(1)])
        }
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func aSimilarPointIsNotThePointItself(server: QdrantTestServer) async throws {
        try await Self.with(server, Self.named, Self.namedPoints) { connection, name in
            let uuid = PointID.uuid(Self.uuid)
            let all: Set<PointID> = [.number(1), .number(2), .number(.max), uuid]
            for id in all {
                let found = try await Self.ids(VectorQuery(.point(id), using: "title"), in: name, on: connection)
                #expect(Set(found) == all.subtracting([id]), "\(id)")
            }
            let first = try await Self.ids(VectorQuery(.point(.number(1)), using: "title"), in: name, on: connection, top: 1)
            #expect(first == [.number(2)])
            let words = try await Self.ids(VectorQuery(.point(.number(1)), using: "words"), in: name, on: connection)
            // Older servers add the points that share no word, behind the others.
            #expect(words.first == .number(2) && !words.contains(.number(1)))
        }
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func theFilterAndTheThresholdNarrowTheSearch(server: QdrantTestServer) async throws {
        let condition = BerryDocument.object([("key", .string("lang")), ("match", .object([("value", .string("vi"))]))])
        let filter = BerryDocument.object([("must", .array([condition]))])
        try await Self.with(server, Self.named, Self.namedPoints) { connection, name in
            let title = VectorQuery(.dense([1, 0.01, 0, 0]), using: "title")
            let filtered = try await Self.ids(title, in: name, on: connection, filter: filter, top: 2)
            #expect(filtered == [.number(1), .uuid(Self.uuid)])
            #expect(try await Self.ids(title, in: name, on: connection, threshold: 0.9) == [.number(1), .number(2)])
        }
    }

    /// The vector without a name stands under an empty one beside a sparse
    /// vector, and for a distance the threshold is the largest one.
    @Test(arguments: QdrantTestServer.qdrantFamily)
    func theVectorWithoutANameIsSearchedWithoutOne(server: QdrantTestServer) async throws {
        let points = #"{"points": [{"id": 1, "vector": {"": [0, 0], "words": {"indices": [3], "values": [1]}}}, {"id": 2, "vector": [3, 4]}]}"#
        let definition = #"{"vectors": {"size": 2, "distance": "Euclid"}, "sparse_vectors": {"words": {}}}"#
        try await Self.with(server, definition, points) { connection, name in
            #expect(try await Self.ids([3, 3], in: name, on: connection) == [.number(2), .number(1)])
            #expect(try await Self.ids([3, 3], in: name, on: connection, threshold: 2) == [.number(2)])
            #expect(try await Self.ids(VectorQuery(.point(.number(1))), in: name, on: connection) == [.number(2)])
            let point = try #require(try await connection.point(.number(1), in: name))
            #expect(point["vector"]?[""] == .vector([0, 0]))
            #expect(point["vector"]?["words"]?["values"] == .vector([1]))
        }
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func vectorsComeOnlyWhenAsked(server: QdrantTestServer) async throws {
        try await Self.with(server, Self.named, Self.namedPoints) { connection, name in
            for withVectors in [true, false] {
                let points = try await Self.documents(
                    .qdrantScroll(collection: name, filter: nil, pageToken: nil, withVectors: withVectors), on: connection
                )
                #expect(points.count == 4)
                #expect(points.allSatisfy { ($0["vector"] != nil) == withVectors })
                let query = VectorQuery(.point(.number(2)), using: "bytes", loadsVectors: withVectors)
                let found = try await Self.documents(
                    .qdrantSearch(collection: name, vector: query, filter: nil, topK: 1, scoreThreshold: nil), on: connection
                )
                let loaded: BerryDocument? = withVectors ? .vector([255, 0]) : nil
                #expect(found.first?["vector"]?["bytes"] == loaded)
            }
            let last = try #require(try await connection.point(.number(.max), in: name))
            #expect(last["payload"]?["lang"] == .string("vi"))
            #expect(last["vector"]?["bytes"] == .vector([0, 255]))
            #expect(last["vector"]?["words"]?["indices"] == .array([.int(4_294_967_295)]))
            #expect(try await connection.point(.number(77), in: name) == nil)
        }
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func aVectorOfTheWrongLengthIsNamed(server: QdrantTestServer) async throws {
        try await Self.with(server, Self.named, Self.namedPoints) { connection, name in
            do {
                _ = try await Self.ids(VectorQuery(.dense([1, 0, 0]), using: "title"), in: name, on: connection)
                Issue.record("the search ran")
            } catch DataSourceError.queryFailed(let message) {
                #expect(message == QueryRefusal.vectorLength(expected: 4, actual: 3).message)
            }
        }
    }
}
