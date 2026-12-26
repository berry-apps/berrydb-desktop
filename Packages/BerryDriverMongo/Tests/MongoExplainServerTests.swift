import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Against every server of `TestServer.mongoFamily`; skipped without one.
@Suite("MongoDB explain on servers", .enabled(if: !TestServer.mongoFamily.isEmpty), .serialized)
struct MongoExplainServerTests {
    private func connect(to server: TestServer) async throws -> MongoWireClient {
        let client = try MongoWireClient(config: config(server))
        try await client.connect()
        return client
    }

    private func config(_ server: TestServer, username: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port, username: username ?? server.username,
            password: server.password, database: server.database, tlsMode: .disable
        )
    }

    /// Fills a collection, and drops it when `body` is done.
    private func withOrders(
        _ count: Int, on server: TestServer, _ body: (String, MongoConnection, MongoWireClient) async throws -> Void
    ) async throws {
        let name = "berry_explain_\(UUID().uuidString.prefix(8))", database = server.database ?? "admin"
        let client = try await connect(to: server)
        let connection = try MongoConnection(config: config(server))
        for start in stride(from: 0, to: count, by: 10_000) {
            let documents = (start..<min(start + 10_000, count)).map { number in
                BerryDocument.object([("_id", .int(Int64(number))), ("n", .int(Int64(number / 10)))])
            }
            _ = try await client.runCommand(
                .object([("insert", .string(name)), ("documents", .array(documents))]), database: database
            )
        }
        let result: Result<Void, any Error>
        do { result = .success(try await body(name, connection, client)) } catch { result = .failure(error) }
        for collection in [name, name + "_copy"] {
            _ = try? await client.runCommand(.object([("drop", .string(collection))]), database: database)
        }
        await connection.close()
        await client.close()
        try result.get()
    }

    private func find(_ collection: String) -> DataSourceQuery {
        .mongoFind(collection: collection, filter: .object([("n", .int(5))]), projection: nil, limit: nil)
    }

    @Test(arguments: TestServer.mongoFamily) func anIndexChangesThePlanAndMeasuringCounts(server: TestServer) async throws {
        try await withOrders(100_000, on: server) { name, connection, client in
            let scan = try await connection.explain(find(name), measuring: nil)
            #expect(scan.contains("COLLSCAN") && !scan.contains("executionStats") && !scan.contains("nReturned"))
            let measured = try await connection.explain(find(name), measuring: .seconds(60))
            #expect(measured.contains("\"totalDocsExamined\"") && measured.contains("100000"))
            let index = BerryDocument.object([("key", .object([("n", .int(1))])), ("name", .string("by_n"))])
            _ = try await client.runCommand(
                .object([("createIndexes", .string(name)), ("indexes", .array([index]))]), database: server.database ?? "admin"
            )
            let indexed = try await connection.explain(find(name), measuring: nil)
            #expect(indexed.contains("IXSCAN") && indexed.contains("by_n") && !indexed.contains("COLLSCAN"))
        }
    }

    @Test(arguments: TestServer.mongoFamily) func planningAWriteWritesNothing(server: TestServer) async throws {
        try await withOrders(10, on: server) { name, connection, client in
            // A server refuses `$out` into `admin`, where the tests sign in.
            let copies = "berry_explain_out"
            let target = BerryDocument.object([("db", .string(copies)), ("coll", .string(name + "_copy"))])
            let query = DataSourceQuery.mongoAggregate(
                collection: name, pipeline: [.object([("$out", target)])]
            )
            #expect(try await connection.explain(query, measuring: nil).contains("$out"))
            await #expect(throws: DataSourceError.self) { try await connection.explain(query, measuring: .seconds(5)) }
            let collections = try await client.listCollections(database: copies)
            #expect(!collections.contains { $0.name == name + "_copy" })
        }
    }

    /// Each document takes 20 ms, so the query runs for some 20 seconds.
    private func slow(_ collection: String) -> DataSourceQuery {
        let wait = BerryDocument.string("function() { sleep(20); return true; }")
        return .mongoFind(collection: collection, filter: .object([("$where", wait)]), projection: nil, limit: nil)
    }

    private func isRunning(_ collection: String, on client: MongoWireClient) async throws -> Bool {
        let all = BerryDocument.object([("$currentOp", .object([("allUsers", .bool(true))]))])
        let match = BerryDocument.object([("$match", .object([("command.explain.find", .string(collection))]))])
        let reply = try await client.runCommand(
            .object([("aggregate", .int(1)), ("pipeline", .array([all, match])), ("cursor", .object([]))]), database: "admin"
        )
        guard case .array(let running)? = reply["cursor"]?["firstBatch"] else { return false }
        return !running.isEmpty
    }

    private func wait(until expected: Bool, _ collection: String, isRunningOn client: MongoWireClient) async throws {
        for _ in 0..<100 {
            if try await isRunning(collection, on: client) == expected { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record(expected ? "the query was not seen on the server" : "the query still runs on the server")
    }

    @Test(arguments: TestServer.mongoFamily) func theTimeLimitEndsAMeasurement(server: TestServer) async throws {
        try await withOrders(1_000, on: server) { name, connection, _ in
            await #expect(throws: ExplainEnded.timeLimit(.milliseconds(300))) {
                try await connection.explain(slow(name), measuring: .milliseconds(300))
            }
        }
    }

    @Test(arguments: TestServer.mongoFamily) func stoppingEndsAMeasurementOnTheServer(server: TestServer) async throws {
        try await withOrders(1_000, on: server) { name, connection, client in
            let query = slow(name)
            let work = Task { try await connection.explain(query, measuring: .seconds(60)) }
            try await wait(until: true, name, isRunningOn: client)
            work.cancel()
            await #expect(throws: (any Error).self) { try await work.value }
            try await wait(until: false, name, isRunningOn: client)
        }
    }

    @Test(arguments: TestServer.mongoFamily) func theServerSaysWhyAnAccountMayNotExplain(server: TestServer) async throws {
        try await withOrders(1, on: server) { name, _, client in
            let user = "berry_explain_\(UUID().uuidString.prefix(8))", database = server.database ?? "admin"
            _ = try await client.runCommand(.object([
                ("createUser", .string(user)), ("pwd", .string(server.password)), ("roles", .array([])),
            ]), database: "admin")
            let connection = try MongoConnection(config: config(server, username: user))
            do {
                _ = try await connection.explain(find(name), measuring: nil)
                Issue.record("explained without the privilege")
            } catch DataSourceError.queryFailed(let message) {
                #expect(message.contains("not authorized on \(database)"))
            }
            await connection.close()
            _ = try? await client.runCommand(.object([("dropUser", .string(user))]), database: "admin")
        }
    }
}
