import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverQdrant

@Suite("Qdrant vector search requests")
struct QdrantVectorSearchTests {
    private static let named = """
        {"vectors": {"title": {"size": 2, "distance": "Cosine"},
                     "pages": {"size": 2, "distance": "Euclid", "multivector_config": {"comparator": "max_sim"}},
                     "bytes": {"size": 2, "distance": "Dot", "datatype": "uint8"}},
         "sparse_vectors": {"words": {}}}
        """
    private static let plain = #"{"vectors": {"size": 2, "distance": "Manhattan"}}"#

    /// Answers like a server with the collection `docs`.
    private struct Server {
        let host: String
        let connection: QdrantConnection

        /// `missingRoute` is answered with a 404 and no reason.
        init(
            params: String, version: String? = "1.20.0", points: String = #"[{"id": 1, "score": 0.5}]"#,
            missingRoute: String? = nil
        ) throws {
            let name = "qdrant-\(UUID().uuidString)".lowercased()
            let session = QdrantStubURLProtocol.session(host: name) { request in
                let url = try #require(request.url)
                if url.path == missingRoute { return (stubResponse(url, status: 404), Data()) }
                let answer: String
                switch url.path {
                case "/collections/docs": answer = "{\"result\": {\"config\": {\"params\": \(params)}}}"
                case "/collections/docs/points/query", "/collections/docs/points/scroll":
                    answer = "{\"result\": {\"points\": \(points)}}"
                case "/collections/docs/points/search", "/collections/docs/points": answer = "{\"result\": \(points)}"
                default: answer = version.map { "{\"title\": \"qdrant\", \"version\": \"\($0)\"}" } ?? "{}"
                }
                return (stubResponse(url, status: 200), Data(answer.utf8))
            }
            let config = ConnectionConfig(driver: .qdrant, name: "test", host: name, port: 6333, password: "key")
            host = name
            connection = try QdrantConnection(config: config, session: session)
        }

        var paths: [String] { QdrantStubURLProtocol.requests(for: host).compactMap { $0.url?.path } }
        /// Of the requests that read points.
        var bodies: [String] { QdrantStubURLProtocol.bodies(for: host).map { String(decoding: $0, as: UTF8.self) } }

        func body() throws -> [String: Any] {
            let data = try #require(QdrantStubURLProtocol.bodies(for: host).last)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        @discardableResult
        func run(_ query: DataSourceQuery) async throws -> [BerryDocument] {
            var documents: [BerryDocument] = []
            for try await event in connection.query(query) {
                if case .items(let batch) = event { documents += batch }
            }
            return documents
        }

        @discardableResult
        func search(_ vector: VectorQuery) async throws -> [BerryDocument] {
            try await run(.qdrantSearch(collection: "docs", vector: vector, filter: nil, topK: 3, scoreThreshold: nil))
        }
    }

    @Test func everyPartOfTheSearchIsSent() async throws {
        let server = try Server(params: Self.named)
        let filter = BerryDocument.object([("must", .array([]))])
        let found = try await server.run(.qdrantSearch(
            collection: "docs", vector: VectorQuery(.dense([0.5, 1]), using: "title", loadsVectors: true),
            filter: filter, topK: 7, scoreThreshold: 0.25
        ))
        #expect(found == [.object([("id", .int(1)), ("score", .double(0.5))])])
        #expect(server.paths.last == "/collections/docs/points/query")
        let body = try server.body()
        #expect(body["query"] as? [Double] == [0.5, 1])
        #expect(body["using"] as? String == "title")
        #expect(body["limit"] as? Int == 7)
        #expect(body["score_threshold"] as? Double == 0.25)
        #expect(body["with_vector"] as? Bool == true)
        #expect(body["filter"] is [String: Any])
    }

    /// `using` for a vector without a name would be the name of another one.
    @Test func theOneVectorWithoutANameNeedsNone() async throws {
        let server = try Server(params: Self.plain)
        try await server.search([1, 2])
        let body = try server.body()
        #expect(body["using"] == nil)
        #expect(body["with_vector"] as? Bool == false)
    }

    @Test(arguments: [
        (PointID.number(.max), "18446744073709551615"),
        (PointID.uuid("5c56c793-69f3-4fbf-87e6-c4bf54c28c26"), "\"5c56c793-69f3-4fbf-87e6-c4bf54c28c26\""),
    ])
    func aPointIsNamedByItsID(id: PointID, text: String) async throws {
        let server = try Server(params: Self.named)
        try await server.search(VectorQuery(.point(id), using: "words"))
        let body = try #require(server.bodies.last)
        #expect(body.contains("\"query\":\(text)"), "\(body)")
    }

    /// As a document has it, the id is a negative number.
    @Test func aPointWithALargeIDIsWritten() async throws {
        let server = try Server(params: Self.plain)
        let id = PointID.number(.max).document
        let whole = BerryDocument.object([("vector", .vector([1, 2]))])
        let changes: [DataSourceChangeSet] = [
            .insert(collection: "docs", document: .object([("id", id), ("vector", .vector([1, 2]))])),
            .update(collection: "docs", id: id, patch: whole),
            .update(collection: "docs", id: id, patch: .object([("payload", .object([]))])),
            .delete(collection: "docs", id: id),
        ]
        for change in changes { _ = try await server.connection.write(change) }
        #expect(server.bodies.count == changes.count)
        for body in server.bodies { #expect(body.contains("18446744073709551615"), "\(body)") }
    }

    @Test(arguments: [
        BerryDocument.object([("vector", .string("abc")), ("payload", .object([]))]),
        .object([("vector", .null), ("payload", .object([]))]),
        .object([("vector", .vector([1, 2])), ("payload", .string("abc"))]),
    ])
    func aPartThatCannotBeWrittenStopsTheWrite(point: BerryDocument) async throws {
        let server = try Server(params: Self.plain)
        await #expect(throws: DataSourceError.self) {
            _ = try await server.connection.write(.update(collection: "docs", id: .int(1), patch: point))
        }
        await #expect(throws: DataSourceError.self) {
            _ = try await server.connection.write(.insert(collection: "docs", document: point))
        }
        #expect(server.paths.isEmpty)
    }

    @Test func aPageCanStartAtALargeID() async throws {
        let server = try Server(params: Self.plain)
        try await server.run(.qdrantScroll(collection: "docs", filter: nil, pageToken: "n:18446744073709551615"))
        #expect(try #require(server.bodies.last).contains("\"offset\":18446744073709551615"))
    }

    @Test func sparseAndMultipleVectorsHaveTheirOwnForm() async throws {
        let server = try Server(params: Self.named)
        try await server.search(VectorQuery(.sparse(indices: [4_294_967_295, 7], values: [0.5, 1]), using: "words"))
        let sparse = try #require(try server.body()["query"] as? [String: Any])
        #expect(sparse["indices"] as? [Int] == [4_294_967_295, 7])
        #expect(sparse["values"] as? [Double] == [0.5, 1])
        try await server.search(VectorQuery(.multi([[0.5, 1], [2, 3]]), using: "pages"))
        #expect(try server.body()["query"] as? [[Double]] == [[0.5, 1], [Double(2).nextUp, 3]])
        try await server.search(VectorQuery(.dense([0.5, 1]), using: "pages"))
        #expect(try server.body()["query"] as? [[Double]] == [[0.5, 1]])
    }

    @Test(arguments: [
        (VectorQuery(.dense([1, 2, 3]), using: "title"), QueryRefusal.vectorLength(expected: 2, actual: 3)),
        (VectorQuery(.dense([1, 2])), QueryRefusal.vectorNotChosen(["bytes", "pages", "title", "words"])),
        (VectorQuery(.point(.number(1)), using: "x"), QueryRefusal.unknownVector("x", known: ["bytes", "pages", "title", "words"])),
        (VectorQuery(.dense([0.5, 2]), using: "bytes"), QueryRefusal.numberIsNoByte),
        (VectorQuery(.dense([1, 2]), using: "words"), QueryRefusal.vectorOfOtherKind(.sparse)),
    ])
    func whatDoesNotFitIsNotSent(vector: VectorQuery, refusal: QueryRefusal) async throws {
        let server = try Server(params: Self.named)
        do {
            try await server.search(vector)
            Issue.record("the search ran")
        } catch DataSourceError.queryFailed(let message) {
            #expect(message == refusal.message)
        }
        #expect(server.paths == ["/collections/docs"])
    }

    /// Before 1.10 only the older search is there. It is asked for what it
    /// has always answered.
    @Test func anOldServerSearchesTheOneVector() async throws {
        let server = try Server(params: Self.plain, version: "1.9.7")
        #expect(try await server.search([1, 2]).count == 1)
        #expect(server.paths.last == "/collections/docs/points/search")
        do {
            try await server.search(VectorQuery(.point(.number(1))))
            Issue.record("the search ran")
        } catch DataSourceError.queryFailed(let message) {
            #expect(message == QueryRefusal.tooOldForVectorQuery(version: "1.9.7").message)
        }
        #expect(server.bodies.count == 1)
    }

    @Test func aSilentOldServerSearchesTheOneVector() async throws {
        let route = "/collections/docs/points/query"
        let server = try Server(params: Self.plain, version: nil, missingRoute: route)
        #expect(try await server.search([1, 2]).count == 1)
        #expect(server.paths.suffix(2) == [route, "/collections/docs/points/search"])
        let named = try Server(params: Self.named, version: nil, missingRoute: route)
        do {
            try await named.search(VectorQuery(.dense([1, 2]), using: "title"))
            Issue.record("the search ran")
        } catch DataSourceError.queryFailed(let message) {
            #expect(message == QueryRefusal.tooOldForVectorQuery(version: nil).message)
        }
        // A server that says it is new has another reason for its 404.
        let new = try Server(params: Self.plain, missingRoute: route)
        await #expect(throws: DataSourceError.self) { try await new.search([1, 2]) }
        #expect(new.paths.last == route)
    }

    @Test func theVersionIsReadOnce() async throws {
        let server = try Server(params: Self.plain)
        try await server.search([1, 2])
        try await server.search([1, 2])
        #expect(server.paths.filter { !$0.hasPrefix("/collections") }.count == 1)
        let silent = try Server(params: Self.plain, version: nil)
        try await silent.search([1, 2])
        #expect(silent.paths.last == "/collections/docs/points/query")
    }

    @Test func theVectorsOfACollectionAreListed() async throws {
        let fields = try await Server(params: Self.named).connection.vectorFields(of: "docs")
        #expect(fields == [
            VectorField(name: "bytes", kind: .dense, size: 2, distance: "Dot", datatype: "uint8"),
            VectorField(name: "pages", kind: .multi, size: 2, distance: "Euclid"),
            VectorField(name: "title", kind: .dense, size: 2, distance: "Cosine"), VectorField(name: "words", kind: .sparse),
        ])
        let mixed = #"{"vectors": {"size": 2, "distance": "Dot"}, "sparse_vectors": {"words": {"modifier": "idf"}}}"#
        let both = try await Server(params: mixed).connection.vectorFields(of: "docs")
        #expect(both == [VectorField(name: nil, kind: .dense, size: 2, distance: "Dot"), VectorField(name: "words", kind: .sparse)])
        #expect(try await Server(params: #"{"vectors": {}}"#).connection.vectorFields(of: "docs").isEmpty)
    }

    /// Not the same as a collection without vectors, which is empty here.
    @Test func aCollectionWithoutADescriptionIsNamed() async throws {
        let server = try Server(params: "null")
        do {
            try await server.search([1, 2])
            Issue.record("the search ran")
        } catch DataSourceError.queryFailed(let message) {
            #expect(message == QueryRefusal.collectionNotDescribed.message)
        }
        #expect(server.paths == ["/collections/docs"])
    }

    @Test func aScrollLoadsTheVectorsOnlyWhenAsked() async throws {
        let points = #"[{"id": 1, "vector": {"title": [0.5, 1], "pages": [[1, 2], [3, 4]], "words": {"indices": [7], "values": [2]}}}]"#
        let server = try Server(params: Self.named, points: points)
        let documents = try await server.run(.qdrantScroll(collection: "docs", filter: nil, pageToken: nil))
        #expect(try server.body()["with_vector"] as? Bool == true)
        let vectors = try #require(documents.first?["vector"])
        #expect(vectors["title"] == .vector([0.5, 1]))
        #expect(vectors["pages"] == .array([.vector([1, 2]), .vector([3, 4])]))
        #expect(vectors["words"]?["indices"] == .array([.int(7)]))
        #expect(vectors["words"]?["values"] == .vector([2]))
        try await server.run(.qdrantScroll(collection: "docs", filter: nil, pageToken: nil, withVectors: false))
        #expect(try server.body()["with_vector"] as? Bool == false)
    }

    @Test func aVectorCanHaveTheNameOfAPartOfASparseOne() async throws {
        let points = #"[{"id": 1, "vector": {"indices": [0.5, 1], "values": {"indices": [7], "values": [2]}}}]"#
        let server = try Server(params: Self.named, points: points)
        let documents = try await server.run(.qdrantScroll(collection: "docs", filter: nil, pageToken: nil))
        let vectors = try #require(documents.first?["vector"])
        #expect(vectors["indices"] == .vector([0.5, 1]))
        #expect(vectors["values"]?["indices"] == .array([.int(7)]))
        #expect(vectors["values"]?["values"] == .vector([2]))
    }

    @Test func onePointIsReadWhole() async throws {
        let server = try Server(params: Self.plain, points: #"[{"id": 1, "payload": {"a": 1}, "vector": [1, 2]}]"#)
        let point = try #require(try await server.connection.point(.number(.max), in: "docs"))
        #expect(point["vector"] == .vector([1, 2]))
        #expect(server.paths == ["/collections/docs/points"])
        #expect(try #require(server.bodies.last).contains("\"ids\":[18446744073709551615]"))
        let bare = try await Server(params: "{}", points: #"[{"id": 1}]"#).connection.point(.number(1), in: "docs")
        #expect(bare?["vector"] == .object([]))
        #expect(try await Server(params: "{}", points: "[]").connection.point(.number(1), in: "docs") == nil)
    }

    @Test func severalPointsAreReadInOneRequest() async throws {
        let server = try Server(params: Self.plain, points: #"[{"id": 2}, {"id": 1}]"#)
        let ids: [PointID] = [.number(1), .number(2), .number(.max)]
        let points = try await server.connection.points(ids, withVectors: false, in: "docs")
        #expect(points.compactMap { $0["id"] } == [.int(2), .int(1)])
        #expect(points.allSatisfy { $0["vector"] == nil })
        #expect(server.paths == ["/collections/docs/points"])
        #expect(try server.body()["with_vector"] as? Bool == false)
        #expect(try #require(server.bodies.last).contains("\"ids\":[1,2,18446744073709551615]"))
    }
}
