import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Lists and stops operations that another connection runs on a real
/// `mongod`, on every server of `TestServer.mongoFamily`.
@Suite("Mongo operations on servers", .enabled(if: !TestServer.mongoFamily.isEmpty), .timeLimit(.minutes(5)))
struct MongoOperationsServerTests {
    private static func connect(_ config: ConnectionConfig) async throws -> MongoConnection {
        let connection = try MongoConnection(config: config)
        try await connection.open()
        return connection
    }

    private static func config(_ server: TestServer, user: String? = nil, password: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port, username: user ?? server.username,
            password: password ?? server.password, database: server.database, tlsMode: .disable
        )
    }

    /// The first operation of the list that `isWanted`, once there is one.
    static func operation(
        on connection: MongoConnection, where isWanted: @escaping @Sendable (SessionSnapshot) -> Bool
    ) async throws -> SessionSnapshot {
        for _ in 0..<2_000 {
            let sessions = try await connection.operations(ownConnections: [:], knownAccess: nil).sessions
            if let found = sessions.first(where: isWanted) { return found }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ConformanceFailure("the operation was never listed")
    }

    /// 6,000 documents, each of which keeps the server busy for a tenth of a
    /// second when `slowFind` reads it.
    private static func fill(_ name: String, on connection: MongoConnection) async throws {
        let documents = (0..<6_000).map { BerryDocument.object([("_id", .int(Int64($0)))]) }
        _ = try await connection.client.runCommand(
            .object([("insert", .string(name)), ("documents", .array(documents))]), database: "admin"
        )
    }

    private static func slowFind(_ name: String, on connection: MongoConnection) -> Task<Void, any Error> {
        Task {
            _ = try await connection.client.runCommand(
                .object([("find", .string(name)), ("filter", .object([("$where", .string("sleep(100) || false"))]))]), database: "admin"
            )
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func aLongFindOfAnotherClientIsListedAndStopped(server: TestServer) async throws {
        let name = "berry_operations_\(UUID().uuidString.prefix(8))"
        let other = try await Self.connect(Self.config(server)), monitor = try await Self.connect(Self.config(server))
        try await Self.fill(name, on: other)
        let find = Self.slowFind(name, on: other)
        try await within(hangLimit) {
            // The server names the plan a moment after it lists the find.
            let listed = try await Self.operation(on: monitor) {
                $0.operation?.collection == name && $0.operation?.readsWholeCollection != nil
            }
            #expect(listed.operation?.readsWholeCollection == true)
            #expect(listed.user == server.username && listed.database == "admin")
            #expect(listed.query.contains("sleep(100)"))
            #expect(listed.key.start == other.serverSessionID?.text)
            #expect(listed.statementAge != nil && listed.runsStatement)

            // The app's own connection is known by its number.
            let own = try await monitor.operations(ownConnections: [#require(other.serverSessionID): .main], knownAccess: nil)
            #expect(own.sessions.first { $0.id == listed.id }?.ownRole == .main)
            #expect(!own.access.isLimited)

            try await monitor.stopOperation(listed.id)
            await #expect(throws: DataSourceError.self) { try await find.value }
            let left = try await monitor.operations(ownConnections: [:], knownAccess: nil).sessions
            #expect(!left.contains { $0.id == listed.id })
        }
        _ = try await monitor.client.runCommand(.object([("drop", .string(name))]), database: "admin")
        await other.close()
        await monitor.close()
    }

    /// The reader of a capped collection waits for the next document.
    @Test(arguments: TestServer.mongoFamily)
    func aCursorThatWaitsForNewDocumentsIsNoScan(server: TestServer) async throws {
        let name = "berry_capped_\(UUID().uuidString.prefix(8))"
        let other = try await Self.connect(Self.config(server)), monitor = try await Self.connect(Self.config(server))
        func run(_ command: String) async throws -> BerryDocument {
            try await other.client.runCommand(ExtendedJSON.parse(command), database: "admin")
        }
        _ = try await run(#"{"create": "\#(name)", "capped": true, "size": 4096}"#)
        _ = try await run(#"{"insert": "\#(name)", "documents": [{"_id": 1}]}"#)
        let opened = try await run(#"{"find": "\#(name)", "tailable": true, "awaitData": true}"#)
        let cursor = try #require(opened["cursor"]?["id"]?.integer)
        let reading = Task {
            _ = try await other.client.runCommand(
                .object([("getMore", .int(cursor)), ("collection", .string(name)), ("maxTimeMS", .int(600_000))]), database: "admin"
            )
        }
        try await within(hangLimit) {
            let listed = try await Self.operation(on: monitor) { $0.operation?.collection == name && $0.rawState == "getmore" }
            #expect(listed.operation?.readsWholeCollection == nil && listed.operation?.planSummary == "COLLSCAN")
            #expect(listed.query.contains("tailable"))
            try await monitor.stopOperation(listed.id)
            await #expect(throws: DataSourceError.self) { try await reading.value }
        }
        _ = try await run(#"{"drop": "\#(name)"}"#)
        await other.close()
        await monitor.close()
    }

    /// A login without `inprog` and `killop` sees and stops its own.
    @Test(arguments: TestServer.mongoFamily)
    func aLoginWithoutThePrivilegesSeesItsOwn(server: TestServer) async throws {
        let name = "berry_operations_\(UUID().uuidString.prefix(8))", user = "berry_reader_\(UUID().uuidString.prefix(8))"
        let admin = try await Self.connect(Self.config(server)), theirs = try await Self.connect(Self.config(server))
        try await Self.fill(name, on: admin)
        try await admin.createUser(username: user, password: "only-reads", roles: ["read"])
        let limited = Self.config(server, user: user, password: "only-reads")
        let reader = try await Self.connect(limited), monitor = try await Self.connect(limited)
        let find = Self.slowFind(name, on: theirs), own = Self.slowFind(name, on: reader)
        try await within(hangLimit) {
            let foreign = try await Self.operation(on: admin) { $0.key.start == theirs.serverSessionID?.text }
            let listed = try await Self.operation(on: monitor) { $0.operation?.collection == name }
            #expect(listed.user == user)
            let snapshot = try await monitor.operations(ownConnections: [:], knownAccess: nil)
            #expect(snapshot.access.missingViewPrivilege == "inprog")
            #expect(!snapshot.sessions.contains { $0.id == foreign.id })

            do {
                try await monitor.stopOperation(foreign.id)
                Issue.record("the server let a reader stop an operation of another login")
            } catch let error as DriverError {
                #expect(error.detail.hasPrefix("killOp: "))
            }
            try await monitor.stopOperation(listed.id)
            await #expect(throws: DataSourceError.self) { try await own.value }
            try await admin.stopOperation(foreign.id)
            await #expect(throws: DataSourceError.self) { try await find.value }
        }
        try await admin.dropUser(username: user)
        _ = try await admin.client.runCommand(.object([("drop", .string(name))]), database: "admin")
        for connection in [admin, theirs, reader, monitor] { await connection.close() }
    }
}
