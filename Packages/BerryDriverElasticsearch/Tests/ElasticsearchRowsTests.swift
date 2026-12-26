import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch ES|QL answers")
struct ElasticsearchRowsTests {
    private struct Read: Sendable {
        var columns: [ColumnMeta] = []
        var rows: [[BerryValue]] = []
        var notices: [ResultNotice] = []
    }

    private func connection(to server: LoopbackHTTPStub) throws -> ElasticsearchConnection {
        try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
    }

    private func rows(of query: String, on server: LoopbackHTTPStub) async throws -> Read {
        let client = try connection(to: server)
        return try await within {
            var result = Read()
            for try await event in client.rows(of: query) {
                switch event {
                case .columns(let columns): result.columns = columns
                case .rows(let batch): result.rows += batch
                case .complete(let stats): result.notices = stats.notices
                }
            }
            return result
        }
    }

    private func rows(
        of query: String = "FROM logs", answering json: String, warning: String? = nil
    ) async throws -> Read {
        let headers = warning.map { ["Warning": $0] } ?? [:]
        let server = try LoopbackHTTPStub { _ in .answer(json, headers: headers) }
        defer { server.stop() }
        return try await rows(of: query, on: server)
    }

    /// An answer with `count` rows of one column.
    private func answer(count: Int, more: String = "") -> String {
        let values = Array(repeating: "[1]", count: count).joined(separator: ",")
        return #"{"took":1\#(more),"columns":[{"name":"n","type":"long"}],"values":[\#(values)]}"#
    }

    // MARK: Values

    /// The forms are those of
    /// https://www.elastic.co/docs/reference/query-languages/esql/esql-multivalued-fields
    /// and of
    /// https://www.elastic.co/docs/reference/query-languages/esql/limitations.
    @Test func everyTypeKeepsItsValue() async throws {
        let cells: [(type: String, json: String, value: BerryValue)] = [
            ("long", "9223372036854775807", .int(.max)),
            ("unsigned_long", "18446744073709551615", .decimal("18446744073709551615")),
            ("unsigned_long", "7", .int(7)),
            ("double", "0.1", .double(0.1)),
            ("double", "3.0", .double(3)),
            ("counter_double", "2", .double(2)),
            ("boolean", "true", .bool(true)),
            ("keyword", #""a\"b""#, .text("a\"b")),
            ("keyword", "null", .null),
            ("date", #""2026-12-26T10:00:00.123Z""#, .text("2026-12-26T10:00:00.123Z")),
            ("date_nanos", #""2026-12-26T10:00:00.123456789Z""#, .text("2026-12-26T10:00:00.123456789Z")),
            ("ip", #""::1""#, .text("::1")),
            ("keyword", #"["a","b/c"]"#, .json(#"["a","b/c"]"#)),
            ("long", "[1,18446744073709551615]", .json("[1,18446744073709551615]")),
            ("double", "[0.1,0.30000000000000004]", .json("[0.1,0.30000000000000004]")),
            ("boolean", "[true,false]", .json("[true,false]")),
            ("_source", #"{"b":{"c":[null]},"a":1}"#, .json(#"{"a":1,"b":{"c":[null]}}"#)),
        ]
        var columns: [String] = []
        for (index, cell) in cells.enumerated() { columns.append(#"{"name":"c\#(index)","type":"\#(cell.type)"}"#) }
        let values = cells.map(\.json).joined(separator: ",")
        let result = try await rows(answering: #"{"columns":[\#(columns.joined(separator: ","))],"values":[[\#(values)]]}"#)
        let row = try #require(result.rows.first)
        #expect(row.count == cells.count)
        for (cell, value) in zip(cells, row) { #expect(value == cell.value, "\(cell.type) \(cell.json)") }
        #expect(result.columns.map(\.declaredType) == cells.map(\.type))
        #expect(result.notices.isEmpty)
    }

    @Test func aColumnTheServerCannotReadIsNamed() async throws {
        let result = try await rows(answering: """
            {"columns":[{"name":"n","type":"long"},{"name":"v","type":"unsupported","original_types":["sparse_vector"]}],
            "values":[[1,null]]}
            """)
        #expect(result.rows == [[.int(1), .null]])
        #expect(result.columns.last?.declaredType == "sparse_vector")
        #expect(result.notices == [.unreadable(columns: ["v"])])
    }

    @Test func moreRowsThanABatchComeWhole() async throws {
        #expect(try await rows(answering: answer(count: 1_201)).rows.count == 1_201)
    }

    // MARK: What the rows do not say

    private static let noLimit = #"299 Elasticsearch-9.5.8-abc "No limit defined, adding default limit of [1000]""#

    @Test func theLimitTheServerAddedIsToldOnlyWhenItWasReached() async throws {
        #expect(try await rows(answering: answer(count: 1_000), warning: Self.noLimit).notices == [.limitOfServer(1_000)])
        #expect(try await rows(answering: answer(count: 999), warning: Self.noLimit).notices.isEmpty)
    }

    @Test func aLimitTheServerDoesNotGoAlongWithIsTold() async throws {
        let full = answer(count: ElasticsearchRows.mostRows)
        #expect(try await rows(of: "FROM logs | LIMIT 20000", answering: full).notices == [.maximumOfServer(10_000)])
        #expect(try await rows(of: "FROM logs | LIMIT 10000", answering: full).notices.isEmpty)
        #expect(try await rows(of: "FROM logs | LIMIT 20000", answering: answer(count: 3)).notices.isEmpty)
    }

    @Test func otherWarningsAreShownAsTheyAre() async throws {
        let failed = #"299 Elasticsearch-9.5.8-abc "Line 1:20: evaluation of [a/b] failed, treating result as null. \"x\" %C3%A9""#
        let result = try await rows(answering: answer(count: 1), warning: "\(failed), \(Self.noLimit), \(failed)")
        #expect(result.notices == [.warning(#"Line 1:20: evaluation of [a/b] failed, treating result as null. "x" é"#)])
    }

    @Test func aPartialResultIsMarkedWithItsReason() async throws {
        #expect(try await rows(answering: answer(count: 1, more: #","is_partial":true"#)).notices == [.partial(reason: nil)])
        #expect(try await rows(answering: answer(count: 1, more: #","is_partial":false"#)).notices.isEmpty)

        let shard = #"{"failures":[{"shard":0,"reason":{"type":"no_shard","reason":"no copy of the shard"}}]}"#
        let local = #","is_partial":true,"_clusters":{"details":{"(local)":\#(shard)}}"#
        #expect(try await rows(answering: answer(count: 1, more: local)).notices == [.partial(reason: "no copy of the shard")])
        let remote = #","is_partial":true,"_clusters":{"details":{"(local)":{"status":"successful"},"eu":\#(shard)}}"#
        #expect(try await rows(answering: answer(count: 1, more: remote)).notices == [.partial(reason: "eu: no copy of the shard")])
    }

    // MARK: Servers without ES|QL

    private static let noHandler = #"{"error":"no handler found for uri [/_query] and method [POST]"}"#
    private static let wrongMethod =
        #"{"error":"Incorrect HTTP method for uri [/_query] and method [POST], allowed: [GET]","status":405}"#

    private static let servers: [(answer: String, status: Int, root: String, reason: QueryRefusal)] = [
        (noHandler, 400, #"{"version":{"distribution":"opensearch","number":"3.3.0"}}"#, .openSearchHasNoESQL(version: "3.3.0")),
        (wrongMethod, 405, #"{"version":{"distribution":"opensearch","number":"1.3.20"}}"#, .openSearchHasNoESQL(version: "1.3.20")),
        (noHandler, 400, #"{"version":{"number":"7.17.29","build_flavor":"default"}}"#, .tooOldForESQL(version: "7.17.29")),
        (noHandler, 400, #"{"version":{"number":"8.10.4"}}"#, .tooOldForESQL(version: "8.10.4")),
        (noHandler, 400, #"{"version":{"number":"9.5.8"}}"#, .esqlNotOffered),
        (noHandler, 400, #"{}"#, .esqlNotOffered),
    ]

    @Test(arguments: servers.indices)
    func theReasonIsNamed(index: Int) async throws {
        let (answer, status, root, reason) = Self.servers[index]
        let server = try LoopbackHTTPStub { request in
            request.line.hasPrefix("GET / ") ? .answer(root) : .answer(answer, status: status)
        }
        defer { server.stop() }
        await #expect {
            _ = try await self.rows(of: "FROM logs", on: server)
        } throws: { error in
            guard case DriverError.queryFailed(let message, _, _) = error else { return false }
            return message == reason.message
        }
    }

    @Test func anErrorInTheQueryStaysTheServersOwn() async throws {
        let server = try LoopbackHTTPStub { _ in
            .answer(#"{"error":{"type":"verification_exception","reason":"Unknown column [x]"},"status":400}"#, status: 400)
        }
        defer { server.stop() }
        await #expect {
            _ = try await self.rows(of: "FROM logs | KEEP x", on: server)
        } throws: { error in
            guard case DriverError.queryFailed(let message, _, _) = error else { return false }
            return message.contains("Unknown column [x]")
        }
        #expect(server.requests.count == 1)
    }

    // MARK: Requests

    @Test func theQueryIsSentAsItWasWritten() async throws {
        let query = "FROM logs\n| WHERE a == \"é\""
        let server = try LoopbackHTTPStub { [json = answer(count: 1)] _ in .answer(json) }
        defer { server.stop() }
        _ = try await rows(of: query, on: server)
        let request = try #require(server.requests.first)
        #expect(request.line.hasPrefix("POST /_query "))
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: String])
        #expect(body == ["query": query])
    }

    /// A read may be sent again when an idle connection turns out to be
    /// closed. What can cost money or change something may not.
    @Test func onlyAReadIsSentAgain() async throws {
        let paid = "FROM logs | COMPLETION a WITH {\"inference_id\": \"m\"}"
        for (query, isRepeated) in [("FROM logs", true), (paid, false)] {
            let server = try LoopbackHTTPStub { [json = answer(count: 1)] request in
                request.line.contains("/_query") && request.earlier == 0 ? .close : .answer(json)
            }
            defer { server.stop() }
            let result = try? await rows(of: query, on: server)
            #expect((result != nil) == isRepeated, "\(query)")
            #expect((server.requests(to: "/_query").count > 1) == isRepeated, "\(query)")
        }
    }

    /// The server ends the query when the connection it came on closes.
    @Test func stoppingClosesTheConnection() async throws {
        let server = try LoopbackHTTPStub { _ in .hold }
        defer { server.stop() }
        let client = try connection(to: server)
        let reading = Task { for try await _ in client.rows(of: "FROM logs") {} }
        try await server.waitForRequests(1, to: "/_query")
        reading.cancel()
        try await within {
            while server.abandoned == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
    }
}
