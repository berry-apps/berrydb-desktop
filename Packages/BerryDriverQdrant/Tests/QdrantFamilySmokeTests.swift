import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

/// Connects to every server of `QdrantTestServer.qdrantFamily`, the baseline
/// Qdrant from `BERRYDB_TEST_QDRANT` and the newest from
/// `BERRYDB_TEST_QDRANT120`, and runs the same checks on each; skipped when
/// neither variable is set. `QdrantConformanceTests` stays on the baseline
/// release only, so this suite is what reaches the newest one.
///
/// `scripts/test-docker.sh` reads the `QdrantFamilySmokeTests GET /` line
/// this suite prints once per server: a parameterized suite whose argument
/// list shrinks still passes, so the line is the evidence that each server
/// was reached.
@Suite("Qdrant family smoke", .enabled(if: !QdrantTestServer.qdrantFamily.isEmpty))
struct QdrantFamilySmokeTests {
    private func url(_ server: QdrantTestServer, _ path: String) -> URL {
        URL(string: "http://\(server.host):\(server.port)\(path)")!
    }

    @Test(arguments: QdrantTestServer.qdrantFamily)
    func reportsServerVersion(server: QdrantTestServer) async throws {
        let (data, _) = try await URLSession.shared.data(from: url(server, "/"))
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let version = try #require(body["version"] as? String, "GET / has no version: \(body)")
        print("QdrantFamilySmokeTests GET / \(server.label): \(version)")
        #expect(!version.isEmpty)
    }

    /// The driver has no call to create a collection, so the collection is
    /// created and removed over the REST API, as `QdrantConformanceTests` does.
    @Test(arguments: QdrantTestServer.qdrantFamily)
    func upsertsAndScrollsAPoint(server: QdrantTestServer) async throws {
        let name = "berry_family_\(UUID().uuidString.prefix(8))"
        var create = URLRequest(url: url(server, "/collections/\(name)"))
        create.httpMethod = "PUT"
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.httpBody = try JSONSerialization.data(withJSONObject: [
            "vectors": ["size": 4, "distance": "Cosine"],
        ])
        let (_, created) = try await URLSession.shared.data(for: create)
        #expect((created as? HTTPURLResponse)?.statusCode == 200)

        let connection = try QdrantConnection(config: ConnectionConfig(
            driver: .qdrant, name: server.label, host: server.host, port: server.port, tlsMode: .disable
        ))
        defer {
            Task {
                await connection.close()
                var delete = URLRequest(url: url(server, "/collections/\(name)"))
                delete.httpMethod = "DELETE"
                _ = try? await URLSession.shared.data(for: delete)
            }
        }

        let result = try await connection.write(.insert(collection: name, document: .object([
            ("id", .int(1)),
            ("vector", .vector([1, 0, 0, 0])),
            ("payload", .object([("label", .string("xin chào"))])),
        ])))
        #expect(result.affectedCount == 1)

        var points: [BerryDocument] = []
        for try await event in connection.query(.qdrantScroll(collection: name, filter: nil, pageToken: nil)) {
            if case .items(let batch) = event { points += batch }
        }
        #expect(points.count == 1)
        #expect(points.first?["id"] == .int(1))
        #expect(points.first?["payload"]?["label"] == .string("xin chào"))
    }
}
