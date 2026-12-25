import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Runs against a real single-node replica set from `BERRYDB_TEST_MONGO_RS`
/// (`host:port[,host:port...]`, see `Tests/docker/compose.yml`'s `mongo-rs`
/// service); skipped when the env var is unset
/// see Tests/docker/compose.yml). Ground truth for the v1 seeds->primary
/// discovery code path — confirms the driver actually lands on a node the
/// SERVER ITSELF reports as primary (re-queried independently after
/// connect), not just "it connected to something".
///
/// A single-node replica set is always its own primary, so the "connected
/// seed isn't primary, reconnect to the host it names" branch never fires
/// against this container — that LOGIC is unit-tested instead
/// (`MongoWireClientTests`, stub transports). See the `mongo-rs` compose
/// comment for why a multi-node topology isn't used here.
@Suite("Mongo replica-set conformance (v1)", .enabled(if: MongoReplicaSetTestServer.mongoReplicaSet != nil))
struct MongoReplicaSetConformanceTests {
    private var server: MongoReplicaSetTestServer { MongoReplicaSetTestServer.mongoReplicaSet! }

    private func splitHostPort(_ raw: String) -> (host: String, port: Int) {
        let parts = raw.split(separator: ":")
        return (String(parts.first ?? ""), parts.count > 1 ? (Int(parts[1]) ?? 27017) : 27017)
    }

    private func makeConfig(
        additionalHosts: [String]? = nil, replicaSet: String? = MongoReplicaSetTestServer.replicaSetName
    ) -> ConnectionConfig {
        let (host, port) = splitHostPort(server.hosts[0])
        let extras = additionalHosts ?? Array(server.hosts.dropFirst())
        return ConnectionConfig(
            driver: .mongodb, name: "test-rs", host: host, port: port,
            database: "berry_rs_test", tlsMode: .disable,
            additionalHosts: extras.isEmpty ? nil : extras,
            mongoReplicaSet: replicaSet
        )
    }

    @Test func driverConnectsAndLandsOnANodeTheServerConfirmsIsPrimary() async throws {
        let client = try MongoWireClient(config: makeConfig())
        try await client.connect() // exercises the real seeds -> primary flow end to end

        // Ground truth: re-query hello independently, straight from the
        // server, right after connect — not inferring success just from
        // "connect() didn't throw".
        let hello = try await client.runCommand(.object([("hello", .int(1))]), database: "admin")
        let info = MongoHelloResponse(hello)
        #expect(info.isWritablePrimary == true)
        #expect(info.setName == MongoReplicaSetTestServer.replicaSetName)
        await client.close()
    }

    /// An index build needs the collection for itself at its start, and waits
    /// while a transaction has written to it.
    @Test func anIndexBuildThatWaitsForALockIsListedAsOne() async throws {
        let name = "berry_index_\(UUID().uuidString.prefix(8))", database = "berry_rs_test"
        var connections: [MongoConnection] = []
        for _ in 0..<3 {
            let connection = try MongoConnection(config: makeConfig())
            try await connection.open()
            connections.append(connection)
        }
        let writer = connections[0], builder = connections[1], monitor = connections[2]
        func run(_ command: String, on connection: MongoConnection) async throws {
            _ = try await connection.client.runCommand(ExtendedJSON.parse(command), database: database)
        }
        try await run(#"{"insert": "\#(name)", "documents": [{"_id": 1}]}"#, on: writer)
        let transaction = #""lsid": {"id": {"$uuid": "\#(UUID().uuidString)"}}, "txnNumber": {"$numberLong": "1"}, "autocommit": false"#
        try await run(#"{"insert": "\#(name)", "documents": [{"_id": 2}], "startTransaction": true, \#(transaction)}"#, on: writer)
        let build = Task {
            let command = #"{"createIndexes": "\#(name)", "indexes": [{"key": {"note": 1}, "name": "by_note"}]}"#
            _ = try await builder.client.runCommand(ExtendedJSON.parse(command), database: database)
        }
        try await within(hangLimit) {
            let waiting = try await MongoOperationsServerTests.operation(on: monitor) {
                $0.operation?.collection == name && $0.waitsForLock
            }
            #expect(waiting.operation?.isIndexBuild == true)
        }
        _ = try await writer.client.runCommand(ExtendedJSON.parse(#"{"abortTransaction": 1, \#(transaction)}"#), database: "admin")
        try await within(hangLimit) { try await build.value }
        try await run(#"{"drop": "\#(name)"}"#, on: writer)
        for connection in connections { await connection.close() }
    }

    @Test func findInsertRoundTripAgainstTheReplicaSetPrimary() async throws {
        let config = makeConfig()
        let connection = try MongoConnection(config: config)
        try await connection.open()
        defer { Task { await connection.close() } }

        let name = "berry_rs_conf_\(UUID().uuidString.prefix(8))"
        defer {
            Task {
                let cleanupClient = try? MongoWireClient(config: config)
                try? await cleanupClient?.connect()
                _ = try? await cleanupClient?.runCommand(.object([("drop", .string(name))]), database: "berry_rs_test")
                await cleanupClient?.close()
            }
        }

        let result = try await connection.write(.insert(collection: name, document: .object([("label", .string("rs-write"))])))
        #expect(result.affectedCount == 1)

        var items: [BerryDocument] = []
        for try await event in connection.query(.mongoFind(collection: name, filter: .object([]), projection: nil, limit: nil)) {
            if case .items(let batch) = event { items += batch }
        }
        #expect(items.count == 1)
        #expect(items.first?["label"] == .string("rs-write"))
    }

    /// Task scope point 6: a `replicaSet=` that doesn't match the server's
    /// real `setName` is a configuration error, surfaced as a connect failure.
    @Test func replicaSetNameMismatchIsRejected() async throws {
        let client = try MongoWireClient(config: makeConfig(replicaSet: "definitely-not-\(MongoReplicaSetTestServer.replicaSetName)"))
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    @Test func driverConnectSucceedsThroughTheDataSourceDriverEntryPoint() async throws {
        let driver = MongoDriver()
        let connection = try await driver.connect(makeConfig())
        defer { Task { await connection.close() } }
        #expect(await connection.ping())
    }

    /// A server without authentication takes a connection with no user. The
    /// reply to `isMaster` names the role in the older field only.
    @Test func aServerWithoutAuthenticationNeedsNoSignIn() async throws {
        let client = try MongoWireClient(config: makeConfig())
        try await client.connect()
        let reply = try await client.runCommand(.object([("isMaster", .int(1)), ("helloOk", .bool(true))]), database: "admin")
        #expect(reply["isWritablePrimary"] == nil)
        #expect(reply["ismaster"] == .bool(true))
        #expect(MongoHelloResponse(reply).helloOk)
        #expect(try await client.listCollections(database: "berry_rs_test").allSatisfy { !$0.name.isEmpty })
        await client.close()
    }
}
