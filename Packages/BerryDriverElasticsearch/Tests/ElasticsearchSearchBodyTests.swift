import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch searches with aggregations, sort and highlighting")
struct ElasticsearchSearchBodyTests {
    /// What the driver sent and gave back for `query`, which the server
    /// answers with `json`.
    private func run(
        _ query: DataSourceQuery, answering json: String
    ) async throws -> (documents: [BerryDocument], stats: DataSourceStats, body: [String: Any]) {
        let server = try LoopbackHTTPStub { _ in .answer(json) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let (documents, stats) = try await within {
            var documents: [BerryDocument] = []
            var stats: DataSourceStats?
            for try await event in connection.query(query) {
                switch event {
                case .items(let batch): documents += batch
                case .complete(let complete): stats = complete
                }
            }
            return (documents, stats)
        }
        let request = try #require(server.requests.last)
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        return (documents, try #require(stats), body)
    }

    @Test func thePartsOfTheBodyAreSentAsTheyAre() async throws {
        let parts = BerryDocument(jsonObject: [
            "sort": [["at": "desc"], ["n": "asc"]], "aggs": ["levels": ["terms": ["field": "level"]]], "min_score": 0.5,
        ] as [String: Any])
        let query = DataSourceQuery.esSearch(index: "logs", query: .null, from: 5, size: 0, parts: parts)
        let body = try await run(query, answering: #"{"hits":{"hits":[]}}"#).body
        #expect(Set(body.keys) == ["query", "from", "size", "sort", "aggs", "min_score"])
        #expect(body["size"] as? Int == 0)
        #expect(body["from"] as? Int == 5)
        #expect(body["min_score"] as? Double == 0.5)
        let sort = try #require(body["sort"] as? [[String: String]])
        #expect(sort == [["at": "desc"], ["n": "asc"]])
    }

    /// The text of the server, so that no number loses a digit and the
    /// buckets keep the order of their keys.
    @Test func aggregationsComeAsTheServerWroteThem() async throws {
        let aggregations = #"{"levels":{"sum_other_doc_count":0,"buckets":[{"key":"a}\"]","doc_count":18446744073709551615,"avg":0.1}]}}"#
        let answer = #"{"took":1,"timed_out":false,"hits":{"total":{"value":3,"relation":"eq"},"hits":[]},"aggregations":\#(aggregations)}"#
        let query = DataSourceQuery.esSearch(index: "logs", query: .null, from: 0, size: 0)
        let (documents, stats, _) = try await run(query, answering: answer)
        #expect(documents.isEmpty)
        #expect(stats.aggregations == aggregations)
        #expect(!stats.isCutShort)
    }

    @Test func aSearchWithoutAggregationsHasNone() async throws {
        let query = DataSourceQuery.esSearch(index: "logs", query: .null, from: 0, size: 10)
        #expect(try await run(query, answering: #"{"hits":{"hits":[]}}"#).stats.aggregations == nil)
    }

    @Test func aHitShowsWhatTheSearchAskedFor() async throws {
        let hit = #"{"_id":"1","_score":null,"_source":{"m":"disk full"},"highlight":{"m":["<em>disk</em> full"]},"sort":[7]}"#
        let query = DataSourceQuery.esSearch(index: "logs", query: .null, from: 0, size: 10)
        let documents = try await run(query, answering: #"{"hits":{"hits":[\#(hit)]}}"#).documents
        let document = try #require(documents.first)
        #expect(document["highlight"]?["m"] == .array([.string("<em>disk</em> full")]))
        #expect(document["sort"] == .array([.int(7)]))
        #expect(document["_source"]?["m"] == .string("disk full"))
    }

    /// `POST /logs/_doc/_search` would save a document.
    @Test func aSearchIsNeverAnotherRequest() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"id":"1","hits":{"hits":[]}}"#) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let refusals: [(String, QueryRefusal)] = [
            ("logs/_doc", .indexHasSlash("logs/_doc")), ("logs/_create", .indexHasSlash("logs/_create")),
            ("_index_template", .noIndexName("_index_template")), ("_scripts", .noIndexName("_scripts")),
            ("_snapshot,logs", .noIndexName("_snapshot,logs")), ("..", .noIndexName("..")),
            ("logs\\_doc", .noIndexName("logs\\_doc")), ("logs\n", .noIndexName("logs\n")), ("", .noIndexName("")),
        ]
        for (index, refusal) in refusals {
            let reads: [DataSourceQuery] = [
                .esSearch(index: index, query: .null, from: 0, size: 10), .esScroll(index: index, query: .null, pageToken: nil),
            ]
            for read in reads {
                do {
                    try await within { for try await _ in connection.query(read) {} }
                    Issue.record("\(index) was searched")
                } catch DataSourceError.queryFailed(let message) {
                    #expect(message == refusal.message)
                }
            }
        }
        #expect(server.requests.isEmpty)
        // Neither is the name of another route: each is a search.
        for index in ["_all", "_all,-logs", "logs,_x", ".kibana", "*"] {
            try await within {
                for try await _ in connection.query(.esSearch(index: index, query: .null, from: 0, size: 10)) {}
            }
        }
        let lines = server.requests.map(\.line)
        #expect(lines.count == 5 && lines.allSatisfy { $0.contains("/_search ") }, "\(lines)")
    }

    /// A write is confirmed under the name of its index, so it has to reach
    /// that one.
    @Test func aWriteIsNeverAnotherRequest() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"_id":"1"}"#) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        for index in ["logs/_doc/1", "_template", ".."] {
            let writes: [DataSourceChangeSet] = [
                .insert(collection: index, document: .object([("a", .int(1))])),
                .update(collection: index, id: .string("1"), patch: .object([("a", .int(1))])),
                .delete(collection: index, id: .string("1")),
                .deleteByFilter(collection: index, filter: .object([("term", .object([]))]), multi: true),
                .dropCollection(collection: index),
            ]
            for change in writes {
                await #expect(throws: DataSourceError.self) { _ = try await connection.write(change) }
            }
            await #expect(throws: DataSourceError.self) {
                try await connection.createCollection(CollectionRef(name: index), options: .object([]))
            }
        }
        #expect(server.requests.isEmpty)
    }

    /// The three writes of one document, which have its id in the path.
    private func write(_ id: String, on server: LoopbackHTTPStub) async throws {
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let writes: [DataSourceChangeSet] = [
            .insert(collection: "logs", document: .object([("_id", .string(id)), ("a", .int(1))])),
            .update(collection: "logs", id: .string(id), patch: .object([("a", .int(1))])),
            .delete(collection: "logs", id: .string(id)),
        ]
        var refused = 0
        for change in writes {
            do {
                _ = try await within { try await connection.write(change) }
            } catch DataSourceError.queryFailed(let message) {
                #expect(message == QueryRefusal.idReadsAsPath(id).message)
                refused += 1
            }
        }
        #expect(refused == 0 || refused == writes.count, "\(id)")
    }

    /// A proxy that resolves the dots would make `DELETE /logs/` of the last
    /// request, which deletes the index.
    @Test(arguments: [".", "..", "a/..", "a/../..", "../b", "a\\..\\..", "./a", "/", "a/", "/a"])
    func anIDThatReadsAsAPathIsNotSent(id: String) async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"_id":"1"}"#) }
        defer { server.stop() }
        try await write(id, on: server)
        #expect(server.requests.isEmpty)
    }

    @Test(arguments: [
        ("a/b", "a%2Fb"), ("https://example.com/?a=1#b", "https:%2F%2Fexample.com%2F%3Fa=1%23b"), ("a%2Fb", "a%252Fb"),
        ("..a", "..a"), ("1.5", "1.5"), ("...", "..."), ("a b", "a%20b"),
    ])
    func anIDIsOnePartOfThePath(id: String, part: String) async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"_id":"1"}"#) }
        defer { server.stop() }
        try await write(id, on: server)
        #expect(server.requests.map(\.line) == [
            "PUT /logs/_doc/\(part)?refresh=true HTTP/1.1", "POST /logs/_update/\(part)?refresh=true HTTP/1.1",
            "DELETE /logs/_doc/\(part)?refresh=true HTTP/1.1",
        ])
    }

    @Test(arguments: [
        (#"{"a":{"b":1},"b":[2, 3] }"#, "[2, 3] "),
        (#"{"a":"b","b":"x,}"}"#, #""x,}""#),
        ("{\"b\" : null,\"a\":1}", "null"),
        (#"{"a":{"b":1}}"#, nil),
        (#"{"a":"\"b\":1"}"#, nil),
    ] as [(String, String?)])
    func theTextOfAnOutermostKey(json: String, text: String?) {
        #expect(ElasticsearchWire.text(of: "b", in: Data(json.utf8)) == text)
    }
}
