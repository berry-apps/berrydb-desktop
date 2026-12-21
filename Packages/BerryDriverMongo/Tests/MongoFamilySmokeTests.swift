import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Connects to every server of `TestServer.mongoFamily`, the baseline
/// MongoDB from `BERRYDB_TEST_MONGO` and the newest from `BERRYDB_TEST_MONGO9`,
/// and runs the same checks on each; skipped when neither variable is set.
/// `MongoConformanceTests` stays on the baseline release only, so this suite is
/// what reaches the newest one: the OP_MSG, BSON and SCRAM code is written by
/// hand, and only a real `mongod` of each release confirms it is accepted.
///
/// `scripts/test-docker.sh` reads the `MongoFamilySmokeTests buildInfo` line
/// this suite prints once per server: a parameterized suite whose argument
/// list shrinks still passes, so the line is the evidence that each server
/// was reached.
@Suite("Mongo family smoke", .enabled(if: !TestServer.mongoFamily.isEmpty))
struct MongoFamilySmokeTests {
    private func config(_ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password,
            database: server.database, tlsMode: .disable
        )
    }

    /// `buildInfo` and `drop` are not part of the driver surface, so they go
    /// straight through the wire client, as `MongoConformanceTests` does.
    private func runCommand(_ server: TestServer, _ body: BerryDocument) async throws -> BerryDocument {
        let client = try MongoWireClient(config: config(server))
        try await client.connect()
        do {
            let reply = try await client.runCommand(body, database: server.database ?? "admin")
            await client.close()
            return reply
        } catch {
            await client.close()
            throw error
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func reportsServerVersion(server: TestServer) async throws {
        let reply = try await runCommand(server, .object([("buildInfo", .int(1))]))
        guard case .string(let version)? = reply["version"] else {
            Issue.record("buildInfo has no version string: \(reply)")
            return
        }
        print("MongoFamilySmokeTests buildInfo \(server.label): \(version)")
        #expect(!version.isEmpty)
    }

    @Test(arguments: TestServer.mongoFamily)
    func insertsAndFindsADocument(server: TestServer) async throws {
        let name = "berry_family_\(UUID().uuidString.prefix(8))"
        let connection = try MongoConnection(config: config(server))
        try await connection.open()
        defer {
            Task {
                await connection.close()
                _ = try? await runCommand(server, .object([("drop", .string(name))]))
            }
        }

        let document = BerryDocument.object([("label", .string("xin chào")), ("n", .int(9_007_199_254_740_993))])
        let result = try await connection.write(.insert(collection: name, document: document))
        #expect(result.affectedCount == 1)

        var found: [BerryDocument] = []
        for try await event in connection.query(
            .mongoFind(collection: name, filter: .object([]), projection: nil, limit: nil)
        ) {
            if case .items(let batch) = event { found += batch }
        }
        #expect(found.count == 1)
        #expect(found.first?["label"] == .string("xin chào"))
        #expect(found.first?["n"] == .int(9_007_199_254_740_993))
    }
}
