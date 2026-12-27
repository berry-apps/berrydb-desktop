import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

@Suite("Operations of MongoDB")
struct MongoOperationsTests {
    /// Shaped like an answer of MongoDB 7.0.
    private static func operation(_ fields: String, id: String = "4242", user: String = "shop_app") throws -> BerryDocument {
        try ExtendedJSON.parse("""
        {"type": "op", "active": true, "opid": \(id), "connectionId": 31, "client": "10.0.4.17:50122", "appName": "checkout",
         "effectiveUsers": [{"user": "\(user)", "db": "admin"}], "secs_running": 12, "microsecs_running": 12500000, \(fields)}
        """)
    }

    private static let find = """
    "op": "query", "ns": "shop.orders", "planSummary": "COLLSCAN", "waitingForLock": false,
    "command": {"find": "orders", "filter": {"note": "late"}, "lsid": {"id": 1}, "$db": "shop"}
    """

    private static func snapshot(_ fields: String, isRouter: Bool = false) throws -> SessionSnapshot {
        try #require(MongoConnection.snapshot(operation(fields), isRouter: isRouter))
    }

    @Test func aFindSaysWhatItReadsAndForHowLong() throws {
        let snapshot = try Self.snapshot(Self.find)
        #expect(snapshot.id.text == "4242")
        #expect(snapshot.user == "shop_app" && snapshot.application == "checkout")
        #expect(snapshot.clientAddress == "10.0.4.17:50122")
        #expect(snapshot.database == "shop")
        #expect(snapshot.operation == OperationDetail(collection: "orders", readsWholeCollection: true, planSummary: "COLLSCAN"))
        #expect(snapshot.state == .active && !snapshot.waitsForLock)
        #expect(snapshot.statementAge == .seconds(12.5))
        #expect(snapshot.query.contains("late"))
        #expect(!snapshot.query.contains("lsid") && !snapshot.query.contains("$db"))
    }

    @Test(arguments: [Double.nan, .infinity, 1e300])
    func aTimeOutOfRangeIsLeftOut(time: Double) throws {
        let fields = try Self.operation(Self.find).fields.map { name, value in (name, name == "microsecs_running" ? BerryDocument.double(time) : value) }
        let snapshot = try #require(MongoConnection.snapshot(.object(fields), isRouter: false))
        #expect(snapshot.id.text == "4242" && snapshot.statementAge == nil)
    }

    @Test func anIndexAndALockAreRecognised() throws {
        let indexed = try Self.snapshot(Self.find.replacingOccurrences(of: "COLLSCAN", with: "IXSCAN { note: 1 }"))
        #expect(indexed.operation?.readsWholeCollection == false && indexed.operation?.planSummary == "IXSCAN { note: 1 }")
        let waiting = try Self.snapshot(Self.find.replacingOccurrences(of: "\"waitingForLock\": false", with: "\"waitingForLock\": true"))
        #expect(waiting.state == .waiting && waiting.waitsForLock)
        let stopped = try Self.snapshot(Self.find + ", \"killPending\": true")
        #expect(stopped.state == .ending && !stopped.runsStatement)
    }

    @Test func aLaterBatchShowsTheQueryItBelongsTo() throws {
        let snapshot = try Self.snapshot("""
        "op": "getmore", "ns": "shop.orders", "command": {"getMore": 77, "collection": "orders"},
        "cursor": {"originatingCommand": {"find": "orders", "filter": {"note": "late"}}}
        """)
        #expect(snapshot.query.contains("late"))
    }

    /// A change stream and the reader of a capped collection wait for what
    /// comes next, for as long as their application runs.
    @Test(arguments: ["tailable", "awaitData"])
    func aCursorThatWaitsForNewDocumentsIsNoScan(flag: String) throws {
        let snapshot = try Self.snapshot("""
        "op": "getmore", "ns": "shop.orders", "planSummary": "COLLSCAN", "command": {"getMore": 77, "collection": "orders"},
        "cursor": {"\(flag)": true, "originatingCommand": {"aggregate": "orders", "pipeline": [{"$changeStream": {}}]}}
        """)
        #expect(snapshot.operation?.readsWholeCollection == nil && snapshot.operation?.planSummary == "COLLSCAN")
        #expect(snapshot.state == .active)
    }

    @Test func theBeginningOfALongCommandIsKept() throws {
        let long = String(repeating: "é", count: 9_000)
        let query = try Self.snapshot(#""op": "query", "ns": "shop.orders", "command": {"find": "orders", "filter": {"note": "\#(long)"}}"#).query
        #expect(query.count == 4_001 && query.hasSuffix("…") && query.contains("orders"))
    }

    @Test func aLongCommandIsShownAsTheServerCutIt() throws {
        #expect(try Self.snapshot(#""op": "query", "ns": "a.b", "command": {"$truncated": "{ find: 'b'..."}"#).query == "{ find: 'b'...")
    }

    /// Only what a client started may be stopped.
    @Test(arguments: [
        #""op": "command", "ns": "admin.$cmd", "command": {"hello": 1, "maxAwaitTimeMS": 10000}"#,
        #""op": "getmore", "ns": "local.oplog.rs", "command": {"getMore": 1, "collection": "oplog.rs"}"#,
        #""op": "none", "ns": """#,
    ])
    func theServersOwnWorkIsMarked(fields: String) throws {
        #expect(try Self.snapshot(fields).state == .background)
    }

    @Test func workOfOtherMembersAndWithoutAConnectionIsTheServersOwn() throws {
        let documents = [
            try Self.operation(Self.find, user: "__system"),
            try ExtendedJSON.parse(#"{"type": "op", "opid": 7, "op": "command", "ns": "shop.orders", "desc": "TTLMonitor"}"#),
        ]
        for document in documents {
            #expect(MongoConnection.snapshot(document, isRouter: false)?.state == .background)
        }
    }

    @Test func anIndexBuildIsRecognised() throws {
        let command = try Self.snapshot(#""op": "command", "ns": "shop.orders", "command": {"createIndexes": "orders"}"#)
        #expect(command.operation?.isIndexBuild == true && command.state == .active)
        let thread = try Self.snapshot("""
        "op": "command", "ns": "shop.orders", "msg": "Index Build: scanning collection", "progress": {"done": 25, "total": 100}
        """)
        #expect(thread.operation?.isIndexBuild == true)
        #expect(thread.progress?.fraction == 0.25)
    }

    @Test(arguments: [
        (#""op": "update", "ns": "shop.orders", "command": {"q": {}, "u": {}}"#, true),
        (#""op": "command", "ns": "shop.orders", "command": {"delete": "orders"}"#, true),
        (#""op": "command", "ns": "shop.orders", "command": {"aggregate": "orders", "pipeline": [{"$merge": "sums"}]}"#, true),
        (#""op": "command", "ns": "shop.orders", "command": {"aggregate": "orders", "pipeline": [{"$match": {}}]}"#, false),
        (find, false),
        (#""op": "getmore", "ns": "shop.orders", "command": {"getMore": 77, "collection": "orders"}"#, false),
        (#""op": "query", "ns": "shop.orders", "command": {"$truncated": "{ find: 'orders'..."}"#, false),
        // What is not known to be a read may be a write.
        (#""op": "command", "ns": "shop.$cmd", "command": {"dropDatabase": 1}"#, true),
        (#""op": "command", "ns": "admin.$cmd", "command": {"reshardCollection": "shop.orders", "key": {"a": 1}}"#, true),
        (#""op": "command", "ns": "shop.orders", "command": {"mapReduce": "orders", "out": "sums"}"#, true),
        (#""op": "command", "ns": "admin.$cmd", "command": {"commitTransaction": 1}"#, true),
        (#""op": "command", "ns": "shop.orders", "command": {"$truncated": "{ aggregate: 'orders'..."}"#, true),
    ])
    func onlyAWriteThroughARouterMayGoOn(fields: String, mayGoOn: Bool) throws {
        #expect(try Self.snapshot(fields, isRouter: true).operation?.mayGoOnOnShards == mayGoOn)
        #expect(try Self.snapshot(fields).operation?.mayGoOnOnShards == false)
    }

    // MARK: Commands

    private static func connection(
        hello: [(String, BerryDocument)] = [], _ handlers: MongoStubTransport.Handler...
    ) async throws -> (MongoConnection, MongoStubTransport) {
        let greeting: MongoStubTransport.Handler = { _ in
            okReply([("isWritablePrimary", .bool(true)), ("maxWireVersion", .int(21)), ("connectionId", .int(9))] + hello)
        }
        let transport = MongoStubTransport(handlers: [greeting] + handlers)
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017, database: "shop")
        let connection = try MongoConnection(config: config, transport: transport)
        try await connection.open()
        return (connection, transport)
    }

    private static func page(_ documents: [BerryDocument], cursor: Int64 = 0, batch: String = "firstBatch") -> BerryDocument {
        okReply([("cursor", .object([(batch, .array(documents)), ("id", .int(cursor))]))])
    }

    private static func refusal(_ message: String, code: Int64) -> BerryDocument {
        .object([("ok", .double(0)), ("errmsg", .string(message)), ("code", .int(code))])
    }

    private static func options(of command: BerryDocument) -> BerryDocument? {
        guard case .array(let stages)? = command["pipeline"] else { return nil }
        return stages.first?["$currentOp"]
    }

    @Test func theListLeavesOutTheRequestAndMarksTheOwnConnections() async throws {
        let first = try Self.operation(Self.find)
        let (connection, transport) = try await Self.connection(
            { command in
                let own = BerryDocument.object([
                    ("type", .string("op")), ("opid", .int(1)), ("connectionId", .int(9)), ("op", .string("command")), ("command", command),
                ])
                return Self.page([own, first], cursor: 5)
            },
            { _ in Self.page([try Self.operation(Self.find, id: "4243")], batch: "nextBatch") }
        )
        #expect(connection.serverSessionID == ServerSessionID(9))
        let snapshot = try await connection.operations(ownConnections: [ServerSessionID(31): .main], knownAccess: nil)
        #expect(snapshot.sessions.map(\.id.text) == ["4242", "4243"])
        #expect(snapshot.sessions.allSatisfy { $0.ownRole == .main })
        #expect(!snapshot.access.isLimited)

        let command = try #require(transport.sentCommands.dropFirst().first)
        #expect(command["$db"] == .string("admin"))
        #expect(command["maxTimeMS"]?.integer == 15_000)
        #expect(Self.options(of: command)?["allUsers"] == .bool(true))
        #expect(Self.options(of: command)?["localOps"] == nil)
        await connection.close()
        #expect(connection.serverSessionID == nil)
    }

    @Test func aRouterIsAskedForItsOwnOperations() async throws {
        let (connection, transport) = try await Self.connection(hello: [("msg", .string("isdbgrid"))], { _ in Self.page([]) })
        _ = try await connection.operations(ownConnections: [:], knownAccess: nil)
        #expect(Self.options(of: try #require(transport.sentCommands.last))?["localOps"] == .bool(true))
    }

    /// Without the privilege one's own operations are listed, and the next
    /// list asks for no more.
    @Test func withoutThePrivilegeTheOwnOperationsAreListed() async throws {
        let (connection, transport) = try await Self.connection(
            { _ in Self.refusal("not authorized on admin to execute command", code: 13) }, { _ in Self.page([]) }
        )
        let snapshot = try await connection.operations(ownConnections: [:], knownAccess: nil)
        #expect(snapshot.access.missingViewPrivilege == "inprog" && snapshot.access.leavesOutSessions)
        let again = try await connection.operations(ownConnections: [:], knownAccess: snapshot.access)
        #expect(again.access == snapshot.access)
        #expect(transport.sentCommands.dropFirst().map { Self.options(of: $0)?["allUsers"] } == [.bool(true), .bool(false), .bool(false)])
    }

    /// A hosted server that refuses the full list for another reason is not
    /// asked for it every few seconds either.
    @Test func aRefusedListIsNotAskedForAgain() async throws {
        let (connection, transport) = try await Self.connection({ _ in Self.refusal("not allowed", code: 8000) }, { _ in Self.page([]) })
        let snapshot = try await connection.operations(ownConnections: [:], knownAccess: nil)
        #expect(snapshot.access.listFailure == "$currentOp: not allowed" && snapshot.access.missingViewPrivilege == nil)
        let again = try await connection.operations(ownConnections: [:], knownAccess: snapshot.access)
        #expect(again.access == snapshot.access)
        #expect(transport.sentCommands.dropFirst().map { Self.options(of: $0)?["allUsers"] } == [.bool(true), .bool(false), .bool(false)])
    }

    /// A list that took too long is no missing privilege, and asking again
    /// at once would only add to what the server has to do.
    @Test func aListThatTookTooLongIsNotAskedForAgain() async throws {
        let (connection, transport) = try await Self.connection({ _ in Self.refusal("operation exceeded time limit", code: 50) })
        await #expect(throws: DriverError.self) { try await connection.operations(ownConnections: [:], knownAccess: nil) }
        #expect(transport.sentCommands.count == 2)
    }

    @Test func aRefusedCommandIsNamed() async throws {
        let (connection, _) = try await Self.connection({ _ in Self.refusal("not allowed", code: 8000) })
        func message(_ work: () async throws -> Void) async -> String {
            do { try await work() } catch let error as DriverError { return error.detail } catch {}
            return ""
        }
        #expect(await message { _ = try await connection.operations(ownConnections: [:], knownAccess: nil) } == "$currentOp: not allowed")
        #expect(await message { try await connection.stopOperation(ServerSessionID(4242)) } == "killOp: not allowed")
    }

    @Test func stoppingSendsWhatTheConfirmationShows() async throws {
        let (connection, transport) = try await Self.connection({ _ in okReply([]) })
        try await connection.stopOperation(ServerSessionID(4242))
        #expect(transport.sentCommands.last?["killOp"]?.integer == 1)
        #expect(transport.sentCommands.last?["op"]?.integer == 4242)
        #expect(connection.stopCommand(for: ServerSessionID(4242)) == "db.adminCommand({ killOp: 1, op: 4242 })")
        #expect(connection.stopCommand(for: ServerSessionID(text: "shardA:7")) == #"db.adminCommand({ killOp: 1, op: "shardA:7" })"#)
    }
}
