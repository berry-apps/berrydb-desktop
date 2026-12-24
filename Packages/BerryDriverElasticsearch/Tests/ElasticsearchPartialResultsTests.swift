import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

/// Elasticsearch answers 200 with the documents it has when a shard fails or
/// the search runs out of time, unless the cluster is set otherwise
/// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-search,
/// `allow_partial_search_results`).
@Suite("Elasticsearch answers with missing documents")
struct ElasticsearchPartialResultsTests {
    private static let failedShard = #""timed_out":false,"_shards":{"total":3,"successful":2,"skipped":0,"failed":1,"#
        + #""failures":[{"shard":0,"index":"i","reason":{"type":"no_shard","reason":"no copy of the shard"}}]}"#

    private static let answers: [(String, MissingResults?)] = [
        (failedShard, .shards(failed: 1, total: 3, reason: "no copy of the shard")),
        (#""timed_out":true,"_shards":{"total":3,"successful":3,"skipped":0,"failed":0}"#, .timedOut),
        (#""timed_out":false,"_shards":{"total":3,"successful":3,"skipped":2,"failed":0}"#, nil),
    ]
    private static let queries = [
        DataSourceQuery.esSearch(index: "i", query: .null, from: 0, size: 10),
        .esScroll(index: "i", query: .null, pageToken: nil),
    ]

    @Test("The documents that came are kept, with why others are missing", arguments: answers, queries)
    func missingResults(answer: (String, MissingResults?), query: DataSourceQuery) async throws {
        let (status, missing) = answer
        let server = try LoopbackHTTPStub { request in
            if request.line.contains("/_pit") { return .answer(#"{"id":"p"}"#) }
            return .answer(#"{\#(status),"hits":{"hits":[{"_id":"1","_source":{},"sort":[1]}]}}"#)
        }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))

        let (count, stats) = try await within {
            var count = 0
            var stats: DataSourceStats?
            for try await event in connection.query(query) {
                switch event {
                case .items(let documents): count += documents.count
                case .complete(let complete): stats = complete
                }
            }
            return (count, stats)
        }

        #expect(count == 1)
        #expect(try #require(stats).missing == missing)
    }
}
