import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMongo

@Suite("MongoDB collections made again")
struct MongoDefinitionTests {
    private func connect(_ handlers: [MongoStubTransport.Handler]) async throws -> (MongoConnection, MongoStubTransport) {
        let transport = MongoStubTransport(handlers: [helloHandler] + handlers)
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017, database: "shop")
        let connection = try MongoConnection(config: config, transport: transport)
        try await connection.open()
        return (connection, transport)
    }

    private static let collation = BerryDocument.object([("locale", .string("vi")), ("version", .string("57.1"))])
    private static let validator = BerryDocument.object([("total", .object([("$gte", .int(0))]))])
    private static let definition = BerryDocument.object([
        ("type", .string("collection")),
        ("options", .object([("collation", collation), ("validator", validator), ("validationAction", .string("warn"))])),
        ("indexes", .array([
            .object([("v", .int(2)), ("key", .object([("_id", .int(1))])), ("name", .string("_id_"))]),
            .object([
                ("v", .int(2)), ("key", .object([("z", .int(1)), ("a", .int(-1))])), ("name", .string("z_a")),
                ("unique", .bool(true)), ("collation", collation),
            ]),
        ])),
    ])

    @Test func aCollectionIsCreatedAndItsRulesAndIndexesFollow() async throws {
        let (connection, transport) = try await connect([{ _ in okReply([]) }])
        #expect(try await connection.create("orders", from: Self.definition).isEmpty)
        let create = try #require(transport.sentCommands.last)
        #expect(create["create"] == .string("orders"))
        #expect(create["collation"] == .object([("locale", .string("vi"))]))
        #expect(create["validator"] == nil && create["validationAction"] == nil)

        #expect(try await connection.complete("orders", from: Self.definition).isEmpty)
        let sent = transport.sentCommands.suffix(2)
        let change = try #require(sent.first), index = try #require(sent.last)
        #expect(change["collMod"] == .string("orders") && change["validator"] == Self.validator)
        #expect(change["validationAction"] == .string("warn"))
        guard case .array(let indexes)? = index["indexes"] else {
            Issue.record("\(index)")
            return
        }
        #expect(indexes == [.object([
            ("key", .object([("z", .int(1)), ("a", .int(-1))])), ("name", .string("z_a")),
            ("unique", .bool(true)), ("collation", .object([("locale", .string("vi"))])),
        ])])
    }

    @Test func aRefusedIndexIsListedAndTheNextOneIsMade() async throws {
        let duplicate: MongoStubTransport.Handler = { command in
            command["createIndexes"] == nil
                ? okReply([])
                : .object([("ok", .int(0)), ("errmsg", .string("E11000 duplicate key")), ("code", .int(11000))])
        }
        let (connection, _) = try await connect([duplicate])
        let refused = try await connection.complete("orders", from: Self.definition)
        #expect(refused == [RefusedSetting(name: "indexes.z_a", reason: "E11000 duplicate key")])
    }

    @Test func aViewKeepsWhatMakesItOne() {
        let view = BerryDocument.object([
            ("type", .string("view")),
            ("options", .object([("viewOn", .string("orders")), ("pipeline", .array([])), ("collation", Self.collation)])),
        ])
        let options = MongoDefinition.options(of: view)
        #expect(options.required.map(\.0) == ["viewOn", "pipeline"])
        #expect(options.settings.map(\.name) == ["collation"])
    }

    /// The new collection takes the name of the old one in one command, so
    /// that one of them is always there.
    @Test func aFilledCollectionTakesThePlaceOfTheOldOne() async throws {
        let (connection, transport) = try await connect([{ _ in okReply([]) }])
        try await connection.replace("orders", with: "orders-new")
        let rename = try #require(transport.sentCommands.last)
        #expect(rename["renameCollection"] == .string("shop.orders-new") && rename["to"] == .string("shop.orders"))
        #expect(rename["dropTarget"] == .bool(true) && rename["$db"] == .string("admin"))
        #expect(!transport.sentCommands.contains { $0["drop"] != nil })
    }

    @Test(arguments: [true, false])
    func aShardedCollectionLacksItsShardKeyInACopy(isSharded: Bool) async throws {
        let router: MongoStubTransport.Handler = { command in
            command["collStats"] == nil ? okReply([("msg", .string("isdbgrid"))]) : okReply([("sharded", .bool(isSharded))])
        }
        let (connection, _) = try await connect([router])
        #expect(try await connection.gaps(of: "orders", definition: Self.definition) == (isSharded ? [.shardKey] : []))
    }

    @Test func anUnauthorizedCommandIsToldFromAFailedOne() async throws {
        let (connection, _) = try await connect([
            { _ in .object([("ok", .int(0)), ("errmsg", .string("not authorized")), ("code", .int(13))]) },
        ])
        await #expect {
            for try await _ in connection.query(.mongoFind(collection: "c", filter: .object([]), projection: nil, limit: nil)) {}
        } throws: { error in
            if case DataSourceError.notAllowed("not authorized") = error { true } else { false }
        }
    }

    /// The server is asked for the next page only once the reader has taken
    /// earlier ones, so a large collection does not collect in memory.
    @Test func pagesWaitForTheirReader() async throws {
        let page: MongoStubTransport.Handler = { _ in
            okReply([("cursor", .object([("nextBatch", .array([.object([("a", .int(1))])])), ("id", .int(7))]))])
        }
        let first: MongoStubTransport.Handler = { _ in
            okReply([("cursor", .object([("firstBatch", .array([.object([("a", .int(1))])])), ("id", .int(7))]))])
        }
        let (connection, transport) = try await connect([first, page])
        let before = transport.sentCommands.count
        var iterator = connection.query(.mongoFind(collection: "c", filter: .object([]), projection: nil, limit: nil)).makeAsyncIterator()
        for _ in 0..<20 { _ = try await iterator.next() }
        // At most the pages that may wait, and the one on its way.
        #expect(transport.sentCommands.count - before <= 20 + 5)
        connection.cancelCurrentQuery()
        await connection.close()
    }
}
