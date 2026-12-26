import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

@Suite("MongoDB pages")
struct MongoPagesTests {
    private func connect(_ handlers: [MongoStubTransport.Handler]) async throws -> (MongoConnection, MongoStubTransport) {
        let transport = MongoStubTransport(handlers: [helloHandler] + handlers)
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017, database: "berrydb")
        let connection = try MongoConnection(config: config, transport: transport)
        try await connection.open()
        return (connection, transport)
    }

    private static func reply(_ ids: Range<Int>, cursor: Int64 = 0) -> MongoStubTransport.Handler {
        { _ in
            let documents = ids.map { BerryDocument.object([("_id", .int(Int64($0)))]) }
            return okReply([("cursor", .object([("firstBatch", .array(documents)), ("id", .int64(cursor))]))])
        }
    }

    static func read(
        _ request: DocumentPageRequest, on connection: MongoConnection
    ) async throws -> (documents: [BerryDocument], next: String?) {
        var documents: [BerryDocument] = []
        var next: String?
        for try await event in connection.page(request) {
            switch event {
            case .items(let batch): documents += batch
            case .complete(let stats): next = stats.nextPageToken
            }
        }
        return (documents, next)
    }

    @Test func oneDocumentMoreTellsThatThereAreOthers() async throws {
        let (connection, transport) = try await connect([Self.reply(0..<3), Self.reply(2..<4)])
        let first = try await Self.read(DocumentPageRequest(collection: "users", size: 2), on: connection)
        #expect(first.documents.count == 2 && first.next == "2")
        let last = try await Self.read(DocumentPageRequest(collection: "users", skip: 2, size: 2), on: connection)
        #expect(last.documents.count == 2 && last.next == nil)

        let command = try #require(transport.sentCommands.last)
        #expect(command["skip"] == .int(2) && command["limit"] == .int(3) && command["batchSize"] == .int(3))
        #expect(command["sort"] == .object([("_id", .int(1))]))
    }

    /// The documents of a page can be too large for one answer.
    @Test func aCursorThatIsStillOpenIsClosed() async throws {
        let (connection, transport) = try await connect([Self.reply(0..<1, cursor: 77), { _ in okReply() }])
        let page = try await Self.read(DocumentPageRequest(collection: "users", size: 2), on: connection)
        #expect(page.documents.count == 1 && page.next == "1")
        #expect(transport.sentCommands.last?["killCursors"] == .string("users"))
        #expect(transport.sentCommands.last?["cursors"] == .array([.int64(77)]))
    }

    @Test func theIDDecidesBetweenEqualValues() {
        func order(_ sort: DocumentSort?) -> BerryDocument? {
            MongoConnection.findCommand(for: DocumentPageRequest(collection: "c", sort: sort, size: 1))["sort"]
        }
        #expect(order(DocumentSort(field: "a.b", ascending: false)) == .object([("a.b", .int(-1)), ("_id", .int(1))]))
        #expect(order(DocumentSort(field: "_id", ascending: false)) == .object([("_id", .int(-1))]))
    }

    /// The server cuts a long command where it lists what it runs, so the tag
    /// has to come before a long filter.
    @Test func theTagStandsBeforeTheFilter() throws {
        let request = DocumentPageRequest(collection: "c", size: 1)
        guard case .object(let fields) = MongoConnection.findCommand(for: request) else {
            Issue.record("not a document")
            return
        }
        #expect(fields.map(\.0).prefix(3) == ["find", "comment", "filter"])
        #expect(fields[1].1 == .string(request.tag))
    }

    @Test func aRefusedPageThrowsWhatTheServerSays() async throws {
        let (connection, _) = try await connect([{ _ in
            .object([("ok", .double(0)), ("errmsg", .string("unknown operator: $foo")), ("code", .int(2))])
        }])
        let error = await #expect(throws: DataSourceError.self) {
            _ = try await Self.read(DocumentPageRequest(collection: "users", size: 2), on: connection)
        }
        #expect(error?.localizedDescription.contains("unknown operator: $foo") == true)
    }

    @Test func theCountIsAskedForWithoutAQuery() async throws {
        let (connection, transport) = try await connect([{ _ in okReply([("n", .int(12))]) }])
        #expect(await connection.estimatedCount(of: "users") == 12)
        let command = try #require(transport.sentCommands.last)
        #expect(command["count"] == .string("users") && command["query"] == nil && command["maxTimeMS"] == .int(1000))
    }
}

extension MongoPagesTests {
    private static func collections(_ entries: [BerryDocument]) -> MongoStubTransport.Handler {
        { _ in okReply([("cursor", .object([("firstBatch", .array(entries)), ("id", .int64(0))]))]) }
    }

    /// Only an entry of the collection without the option says that texts are
    /// compared byte by byte.
    @Test func aCollationIsRuledOutOnlyByTheServer() async throws {
        func entry(_ name: String, _ options: [(String, BerryDocument)]) -> BerryDocument {
            .object([("name", .string(name)), ("type", .string("collection")), ("options", .object(options))])
        }
        let german = ("collation", BerryDocument.object([("locale", .string("de"))]))
        let (connection, transport) = try await connect([
            Self.collections([entry("users", [])]), Self.collections([entry("users", [german])]),
            Self.collections([]), Self.collections([entry("other", [])]),
            { _ in .object([("ok", .double(0)), ("errmsg", .string("not authorized")), ("code", .int(13))]) },
        ])
        var answers: [Bool] = []
        for _ in 0..<5 { answers.append(await connection.hasOwnCollation("users")) }
        #expect(answers == [false, true, true, true, true])
        let command = try #require(transport.sentCommands.last)
        #expect(command["listCollections"] == .int(1) && command["filter"] == .object([("name", .string("users"))]))
    }
}

/// Reads whole collections page by page on every server of
/// `TestServer.mongoFamily`: only a real one puts values of many types in
/// order.
@Suite("MongoDB pages on servers", .enabled(if: !TestServer.mongoFamily.isEmpty), .timeLimit(.minutes(5)))
struct MongoPagesServerTests {
    private static let values: [BerryDocument?] = [
        nil, .null, .int(3), .int64(3), .double(3), .double(2.5), .double(.nan), .string("a"), .string("b"), .bool(true),
        .array([]), .array([.int(1), .int(9)]), .array([.string("a")]), .object([("x", .int(1))]),
        .objectID("56e1fc72e0c917e9c4714161"), .date(milliseconds: 1_769_851_800_123), .binary(Data([1, 2])),
        .bson(.decimal128(Decimal128("3.5")!)), .bson(.regularExpression(pattern: "^a", options: "i")),
        .bson(.timestamp(seconds: 1, increment: 2)), .bson(.minKey), .bson(.maxKey),
    ]
    private static let ids: [BerryDocument] = [
        .int(1), .string("1"), .double(1.5), .objectID("56e1fc72e0c917e9c4714162"), .date(milliseconds: 1), .bool(false),
        .object([("k", .int(1))]), .binary(subtype: 4, Data(0..<16)), .null,
    ]

    private func withCollection(
        _ server: TestServer, _ documents: [BerryDocument], _ body: (MongoConnection, String) async throws -> Void
    ) async throws {
        let connection = try MongoConnection(config: ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database, tlsMode: .disable
        ))
        try await connection.open()
        let name = "berry_pages_\(UUID().uuidString.prefix(8))"
        for document in documents { _ = try await connection.write(.insert(collection: name, document: document)) }
        let result: Result<Void, any Error>
        do { result = .success(try await body(connection, name)) } catch { result = .failure(error) }
        _ = try? await connection.write(.dropCollection(collection: name))
        await connection.close()
        try result.get()
    }

    /// Several documents for each value, with ids of every type.
    private static var mixed: [BerryDocument] {
        var documents: [BerryDocument] = []
        for (index, value) in values.enumerated() {
            for copy in 0..<3 {
                let number = index * 3 + copy
                let id = number < ids.count ? ids[number] : .int(Int64(100 + number))
                var fields: [(String, BerryDocument)] = [("_id", id)]
                if let value { fields.append(("v", value)) }
                documents.append(.object(fields))
            }
        }
        return documents
    }

    @Test(arguments: TestServer.mongoFamily)
    func everyPageTogetherHoldsEachDocumentOnce(server: TestServer) async throws {
        let documents = Self.mixed
        let expected = Set(documents.map { ExtendedJSON.text($0["_id"] ?? .null) })
        try await withCollection(server, documents) { connection, name in
            let orders = [
                nil, DocumentSort(field: "v", ascending: true), DocumentSort(field: "v", ascending: false),
                DocumentSort(field: "_id", ascending: false), DocumentSort(field: "absent", ascending: true),
            ]
            for sort in orders {
                var read: [String] = []
                var next: String?
                repeat {
                    let request = DocumentPageRequest(collection: name, sort: sort, skip: read.count, size: 7)
                    let page = try await MongoPagesTests.read(request, on: connection)
                    read += page.documents.map { ExtendedJSON.text($0["_id"] ?? .null) }
                    next = page.next
                } while next != nil && read.count <= documents.count
                #expect(read.count == documents.count)
                #expect(Set(read) == expected)
            }
            #expect(await connection.estimatedCount(of: name) == Int64(documents.count))
        }
    }

    /// Each value finds the documents that hold it, and null and a missing
    /// field are told apart.
    @Test(arguments: TestServer.mongoFamily)
    func aFilterByAValueFindsItsOwnDocument(server: TestServer) async throws {
        var documents: [BerryDocument] = []
        for (index, value) in Self.values.enumerated() {
            var fields: [(String, BerryDocument)] = [("_id", .int(Int64(index)))]
            if let value { fields += [("v", value), ("odd.name", value), ("$odd", value)] }
            documents.append(.object(fields))
        }
        try await withCollection(server, documents) { connection, name in
            for (index, value) in Self.values.enumerated() {
                for field in ["v", "odd.name", "$odd"] {
                    let filter = try #require(DocumentFilter.matching([field], value, kind: .document))
                    // The way it goes through the filter field.
                    let sent = try #require(try DocumentFilter.parse(ExtendedJSON.text(filter), kind: .document))
                    let request = DocumentPageRequest(collection: name, filter: sent, size: 100)
                    let ids = try await MongoPagesTests.read(request, on: connection).documents.compactMap { $0["_id"]?.integer }
                    #expect(ids.contains(Int64(index)), "\(field): \(ExtendedJSON.text(filter))")
                    if value == nil || value == .null { #expect(ids == [Int64(index)], "\(field): \(ExtendedJSON.text(filter))") }
                }
            }
        }
    }

    /// Stopped by its tag over another connection, a slow page ends and
    /// leaves its own connection free for the next one.
    @Test(arguments: TestServer.mongoFamily)
    func aSlowPageIsFoundByItsTagAndStopped(server: TestServer) async throws {
        let documents = (0..<600).map { BerryDocument.object([("_id", .int(Int64($0)))]) }
        try await withCollection(server, documents) { connection, name in
            let slow = DocumentPageRequest(
                collection: name, filter: .object([("$where", .string("sleep(100) || false"))]), size: 10
            )
            let page = Task { try await MongoPagesTests.read(slow, on: connection) }
            let monitor = try MongoConnection(config: ConnectionConfig(
                driver: .mongodb, name: server.label, host: server.host, port: server.port, username: server.username,
                password: server.password, database: server.database, tlsMode: .disable
            ))
            try await monitor.open()
            let running = try await MongoOperationsServerTests.operation(on: monitor) { $0.query.contains(slow.tag) }
            try await monitor.stopOperation(running.key.id)
            await monitor.close()
            await #expect(throws: DataSourceError.self) { _ = try await page.value }
            let next = try await MongoPagesTests.read(DocumentPageRequest(collection: name, size: 10), on: connection)
            #expect(next.documents.count == 10 && next.next == "10")
        }
    }
}
