import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

/// ES|QL and whole search bodies against every server of
/// `ElasticsearchTestServer.elasticsearchFamily`. Skipped when none is set.
@Suite("Elasticsearch queries on servers", .enabled(if: !ElasticsearchTestServer.elasticsearchFamily.isEmpty))
struct ElasticsearchQueryServerTests {
    private static let mapping = #"""
        {"mappings": {
            "properties": {
                "service": {"type": "keyword"},
                "at": {"type": "date"},
                "nanos": {"type": "date_nanos"},
                "big": {"type": "unsigned_long"},
                "tags": {"type": "keyword"},
                "message": {"type": "text", "fields": {"raw": {"type": "keyword"}}},
                "items": {"type": "nested", "properties": {"sku": {"type": "keyword"}}},
                "alias_of_service": {"type": "alias", "path": "service"}
            },
            "runtime": {"hour": {"type": "long", "script": {"source": "emit(doc['at'].value.getHour())"}}}
        }}
        """#

    private static let documents = [
        #"{"service":"api","at":"2026-12-26T10:05:00Z","nanos":"2026-12-26T10:05:00.123456789Z","big":18446744073709551615,"tags":["a","b"],"message":"disk full"}"#,
        #"{"service":"api","at":"2026-12-26T10:25:00Z","message":"disk slow"}"#,
        #"{"service":"api","at":"2026-12-26T11:00:00Z","message":"all well"}"#,
        #"{"service":"web","at":"2026-12-26T10:59:00Z","message":"disk gone","items":[{"sku":"x"}]}"#,
    ]

    private func send(_ method: String, _ path: String, on server: ElasticsearchTestServer, body: String? = nil) async throws {
        let url = try #require(URL(string: "http://\(server.host):\(server.port)\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        try #require((200..<300).contains(status), "\(method) \(path): \(String(decoding: data, as: UTF8.self))")
    }

    /// Runs `body` with an index of the documents above.
    private func withIndex(
        on server: ElasticsearchTestServer, _ body: (ElasticsearchConnection, String) async throws -> Void
    ) async throws {
        let index = "berry_query_\(UUID().uuidString.prefix(8).lowercased())"
        try await send("PUT", "/\(index)", on: server, body: Self.mapping)
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: server.label, host: server.host, port: server.port, tlsMode: .disable
        ))
        do {
            for (number, document) in Self.documents.enumerated() {
                try await send("PUT", "/\(index)/_doc/\(number)?refresh=true", on: server, body: document)
            }
            try await body(connection, index)
        } catch {
            await connection.close()
            try? await send("DELETE", "/\(index)", on: server)
            throw error
        }
        await connection.close()
        try await send("DELETE", "/\(index)", on: server)
    }

    private func rows(
        of query: String, on connection: ElasticsearchConnection
    ) async throws -> (columns: [ColumnMeta], rows: [[BerryValue]], notices: [ResultNotice]) {
        try await within {
            var columns: [ColumnMeta] = []
            var rows: [[BerryValue]] = []
            var notices: [ResultNotice] = []
            for try await event in connection.rows(of: query) {
                switch event {
                case .columns(let all): columns = all
                case .rows(let batch): rows += batch
                case .complete(let stats): notices = stats.notices
                }
            }
            return (columns, rows, notices)
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func countsByServiceAndHour(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            let query = """
                FROM \(index)
                | STATS n = COUNT(*) BY service, hour = DATE_TRUNC(1 hour, at)
                | SORT service, hour
                | LIMIT 10
                """
            let result = try await rows(of: query, on: connection)
            #expect(result.columns.map(\.name) == ["n", "service", "hour"])
            #expect(result.rows == [
                [.int(2), .text("api"), .text("2026-12-26T10:00:00.000Z")],
                [.int(1), .text("api"), .text("2026-12-26T11:00:00.000Z")],
                [.int(1), .text("web"), .text("2026-12-26T10:00:00.000Z")],
            ])
            #expect(result.notices.isEmpty)
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func valuesKeepEveryDigit(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            let query = "FROM \(index) METADATA _id | SORT _id | KEEP big, nanos, tags | LIMIT 2"
            let result = try await rows(of: query, on: connection)
            #expect(result.rows == [
                [.decimal("18446744073709551615"), .text("2026-12-26T10:05:00.123456789Z"), .json(#"["a","b"]"#)],
                [.null, .null, .null],
            ])
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func theLimitOfTheServerIsTold(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            // Twice each, up to 4 · 2^9 rows.
            let doubling = Array(repeating: "| EVAL x = [1, 2] | MV_EXPAND x ", count: 9).joined()
            let all = try await rows(of: "FROM \(index) \(doubling)", on: connection)
            #expect(all.rows.count == 1_000)
            #expect(all.notices == [.limitOfServer(1_000)])
            let some = try await rows(of: "FROM \(index)", on: connection)
            #expect(some.rows.count == Self.documents.count)
            #expect(!some.notices.contains(.limitOfServer(1_000)))
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func anErrorNamesWhatIsWrong(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            await #expect {
                _ = try await rows(of: "FROM \(index) | KEEP missing", on: connection)
            } throws: { error in
                guard case DriverError.queryFailed(let message, _, _) = error else { return false }
                return message.contains("missing")
            }
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func aggregationsSortAndHighlighting(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            let counted = try await search(connection, .esSearch(
                index: index, query: .null, from: 0, size: 0,
                parts: BerryDocument(jsonObject: ["aggs": ["services": ["terms": ["field": "service"]]]] as [String: Any])
            ))
            #expect(counted.documents.isEmpty)
            let text = try #require(counted.stats?.aggregations)
            let aggregations = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let services = try #require(aggregations["services"] as? [String: Any])
            let buckets = try #require(services["buckets"] as? [[String: Any]])
            #expect(buckets.compactMap { $0["key"] as? String } == ["api", "web"])
            #expect(buckets.compactMap { $0["doc_count"] as? Int } == [3, 1])

            let found = try await search(connection, .esSearch(
                index: index, query: BerryDocument(jsonObject: ["match": ["message": "disk"]] as [String: Any]), from: 0, size: 2,
                parts: BerryDocument(jsonObject: [
                    "sort": [["at": "desc"]], "highlight": ["fields": ["message": [String: Any]()]],
                ] as [String: Any])
            ))
            #expect(found.documents.compactMap { $0["_id"] } == [.string("3"), .string("1")])
            #expect(found.documents.first?["highlight"]?["message"] == .array([.string("<em>disk</em> gone")]))
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func everyKindOfFieldHasAName(server: ElasticsearchTestServer) async throws {
        try await withIndex(on: server) { connection, index in
            let alias = "\(index)_alias"
            try await send("PUT", "/\(index)/_alias/\(alias)", on: server)
            let names = try await connection.searchNames()
            #expect(names.contains(SearchName(name: index, kind: .index)))
            #expect(names.contains(SearchName(name: alias, kind: .alias)))

            let expected: Set<SearchField> = [
                SearchField(name: "alias_of_service", type: "keyword"), SearchField(name: "at", type: "date"),
                SearchField(name: "big", type: "unsigned_long"), SearchField(name: "hour", type: "long"),
                SearchField(name: "items", type: "nested"), SearchField(name: "items.sku", type: "keyword"),
                SearchField(name: "message", type: "text"), SearchField(name: "message.raw", type: "keyword"),
                SearchField(name: "nanos", type: "date_nanos"), SearchField(name: "service", type: "keyword"),
                SearchField(name: "tags", type: "keyword"),
            ]
            for name in [index, alias, "\(index)*"] {
                #expect(Set(try await connection.fields(of: name)) == expected, "\(name)")
            }
            #expect(try await connection.fields(of: "berry_missing_index").isEmpty)
        }
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func aDataStreamHasAName(server: ElasticsearchTestServer) async throws {
        let stream = "berry-stream-\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: server.label, host: server.host, port: server.port, tlsMode: .disable
        ))
        let template = #"{"index_patterns": ["\#(stream)"], "data_stream": {}, "priority": 500}"#
        try await send("PUT", "/_index_template/\(stream)", on: server, body: template)
        do {
            try await send("PUT", "/_data_stream/\(stream)", on: server)
            let names = try await connection.searchNames()
            #expect(names.contains(SearchName(name: stream, kind: .dataStream)))
            let fields = try await connection.fields(of: stream)
            #expect(fields.contains(SearchField(name: "@timestamp", type: "date")))
        } catch {
            Issue.record(error)
        }
        try? await send("DELETE", "/_data_stream/\(stream)", on: server)
        try await send("DELETE", "/_index_template/\(stream)", on: server)
        await connection.close()
    }

    private func search(
        _ connection: ElasticsearchConnection, _ query: DataSourceQuery
    ) async throws -> (documents: [BerryDocument], stats: DataSourceStats?) {
        try await within {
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
    }
}
