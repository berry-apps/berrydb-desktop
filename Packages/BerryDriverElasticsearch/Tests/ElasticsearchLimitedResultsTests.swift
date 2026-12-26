import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

/// A result that a limit of the app's own ends says so.
@Suite("Elasticsearch results with more documents behind them")
struct ElasticsearchLimitedResultsTests {
    /// What the driver says of `query` when the server has `total` documents
    /// and returns `returned` of them.
    private func stats(
        _ query: DataSourceQuery, returned: Int, total: String?
    ) async throws -> (stats: DataSourceStats, requests: [String]) {
        let hits = (0..<returned).map { #"{"_id":"\#($0)","_source":{},"sort":[\#($0)]}"# }.joined(separator: ",")
        let count = total.map { #""total":\#($0),"# } ?? ""
        let server = try LoopbackHTTPStub { request in
            if request.line.contains("/_pit") { return .answer(#"{"id":"p"}"#) }
            return .answer(#"{"timed_out":false,"hits":{\#(count)"hits":[\#(hits)]}}"#)
        }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let complete = try await within {
            var last: DataSourceStats?
            for try await event in connection.query(query) {
                if case .complete(let stats) = event { last = stats }
            }
            return last
        }
        return (try #require(complete), server.requests.map(\.line))
    }

    private let scroll = DataSourceQuery.esScroll(index: "i", query: .null, pageToken: nil)

    @Test(arguments: [#"{"value":501,"relation":"eq"}"#, #"{"value":10000,"relation":"gte"}"#])
    func aScrollShowsItsFirstPage(total: String) async throws {
        let stats = try await stats(scroll, returned: 500, total: total).stats
        #expect(stats.isCutShort)
        #expect(stats.nextPageToken != nil)
    }

    /// A full page can be all there is, and nothing is open on the server
    /// then.
    @Test func aScrollOfExactlyOnePageIsWhole() async throws {
        let (stats, requests) = try await stats(scroll, returned: 500, total: #"{"value":500,"relation":"eq"}"#)
        #expect(!stats.isCutShort)
        #expect(stats.nextPageToken == nil)
        #expect(requests.last?.hasPrefix("DELETE /_pit") == true)
    }

    /// Without a count only the next page can tell, which a backup reads.
    @Test func aFullPageWithoutACountHasANextOne() async throws {
        #expect(try await stats(scroll, returned: 500, total: nil).stats.nextPageToken != nil)
    }

    /// The count is of the whole scroll and not of what is left.
    @Test func aLaterPageGoesOnWhileItIsFull() async throws {
        let first = try await stats(scroll, returned: 500, total: #"{"value":501,"relation":"eq"}"#).stats
        let token: String = try #require(first.nextPageToken)
        let next = DataSourceQuery.esScroll(index: "i", query: .null, pageToken: token)
        #expect(try await stats(next, returned: 500, total: #"{"value":500,"relation":"eq"}"#).stats.nextPageToken != nil)
    }

    /// `size` in the query is the person's own limit, as `LIMIT` is in SQL.
    @Test func aSearchSaysWhenTheAppsOwnSizeEndedIt() async throws {
        func isCutShort(from: Int = 0, size: Int?, total: String?) async throws -> Bool {
            let query = DataSourceQuery.esSearch(index: "i", query: .null, from: from, size: size)
            return try await stats(query, returned: 50, total: total).stats.isCutShort
        }
        #expect(try await isCutShort(size: nil, total: #"{"value":51,"relation":"eq"}"#))
        #expect(try await isCutShort(size: nil, total: #"{"value":10000,"relation":"gte"}"#))
        #expect(try await !isCutShort(size: nil, total: #"{"value":50,"relation":"eq"}"#))
        #expect(try await !isCutShort(from: 1, size: nil, total: #"{"value":51,"relation":"eq"}"#))
        #expect(try await !isCutShort(size: nil, total: nil))
        #expect(try await !isCutShort(size: 50, total: #"{"value":51,"relation":"eq"}"#))
    }
}
