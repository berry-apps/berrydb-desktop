import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

/// Connects to every server of `ElasticsearchTestServer.elasticsearchFamily`,
/// the baseline Elasticsearch from `BERRYDB_TEST_ELASTICSEARCH` and
/// the newest from `BERRYDB_TEST_ELASTICSEARCH96`, and runs the same checks
/// on each; skipped when neither variable is set.
/// `ElasticsearchConformanceTests` stays on the baseline release only, so this
/// suite is what reaches the newest one.
///
/// `scripts/test-docker.sh` reads the `ElasticsearchFamilySmokeTests GET /`
/// line this suite prints once per server: a parameterized suite whose
/// argument list shrinks still passes, so the line is the evidence that each
/// server was reached.
@Suite("Elasticsearch family smoke", .enabled(if: !ElasticsearchTestServer.elasticsearchFamily.isEmpty))
struct ElasticsearchFamilySmokeTests {
    private func url(_ server: ElasticsearchTestServer, _ path: String) -> URL {
        URL(string: "http://\(server.host):\(server.port)\(path)")!
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func reportsServerVersion(server: ElasticsearchTestServer) async throws {
        let (data, _) = try await URLSession.shared.data(from: url(server, "/"))
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let version = try #require(
            (body["version"] as? [String: Any])?["number"] as? String, "GET / has no version.number: \(body)"
        )
        print("ElasticsearchFamilySmokeTests GET / \(server.label): \(version)")
        #expect(!version.isEmpty)
    }

    @Test(arguments: ElasticsearchTestServer.elasticsearchFamily)
    func indexesAndSearchesADocument(server: ElasticsearchTestServer) async throws {
        let name = "berry_family_\(UUID().uuidString.prefix(8).lowercased())"
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: server.label, host: server.host, port: server.port, tlsMode: .disable
        ))
        defer {
            Task {
                await connection.close()
                var delete = URLRequest(url: url(server, "/\(name)"))
                delete.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: delete)
            }
        }
        try await connection.createCollection(CollectionRef(name: name), options: .object([]))

        let result = try await connection.write(.insert(
            collection: name, document: .object([("label", .string("xin chào")), ("n", .int(7))])
        ))
        #expect(result.affectedCount == 1)

        // The driver writes with refresh=true, so the document is searchable
        // as soon as the write returns.
        var hits: [BerryDocument] = []
        for try await event in connection.query(
            .esSearch(index: name, query: .object([("term", .object([("n", .int(7))]))]), from: 0, size: 10)
        ) {
            if case .items(let batch) = event { hits += batch }
        }
        #expect(hits.count == 1)
        #expect(hits.first?["_source"]?["label"] == .string("xin chào"))
    }
}
