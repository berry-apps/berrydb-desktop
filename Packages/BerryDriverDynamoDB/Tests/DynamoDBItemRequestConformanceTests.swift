import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

/// What the item editor and the form rely on, against dynamodb-local.
@Suite("DynamoDB item requests on dynamodb-local", .enabled(if: DynamoDBTestServer.dynamodb != nil))
struct DynamoDBItemRequestConformanceTests {
    private static let number = "-12345678901234567890123456789012345678"

    /// The partition key is a reserved word
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ReservedWords.html).
    private static let item: DynamoDBItem = [
        "name": .string("a"), "year": .string("1"), "status": .string("open"), "empty": .string(""),
        "number": .number(number), "blob": .binary(Data([0x00, 0xFF])), "yes": .bool(true), "nothing": .null,
        "list": .list([.number("1"), .list([]), .map([:])]),
        "map": .map(["size": .numberSet(["3", "10"]), "deep": .map(["b": .binarySet([Data([1])])])]),
        "tags": .stringSet(["x", "y"]), "a.b \"c\" #d": .string("path"),
    ]

    private struct Table {
        let connection: DynamoDBConnection
        let keys: DynamoDBKeySchema
    }

    private func withTable(_ body: (Table) async throws -> Void) async throws {
        let server = try #require(DynamoDBTestServer.dynamodb)
        let fixtures = DynamoDBLiveFixtures(server: server)
        let name = "items_" + UUID().uuidString.lowercased()
        try await fixtures.createTable(
            name: name, partitionKey: "name", sortKey: "year",
            globalSecondaryIndex: .init(name: "by_status", partitionKey: "status", sortKey: "year")
        )
        let connection = try await DynamoDBConnection(config: ConnectionConfig(
            driver: .dynamodb, name: "test", host: server.host, port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        ))
        do {
            try await body(Table(connection: connection, keys: try await connection.tableDetails(of: name).keys))
        } catch {
            await connection.close()
            await fixtures.deleteTable(name: name)
            throw error
        }
        await connection.close()
        await fixtures.deleteTable(name: name)
    }

    private func read(_ item: DynamoDBItem, in table: Table) async throws -> DynamoDBItem? {
        try await table.connection.send(DynamoDBItemChange.reread(item, keys: table.keys)).items.first
    }

    /// The code the server refused `request` with, nil when it was carried
    /// out.
    private func refusal(_ request: DynamoDBItemRequest, in table: Table) async throws -> String? {
        do {
            _ = try await table.connection.send(request)
            return nil
        } catch DriverError.queryFailed(_, _, let fields) {
            return fields?.code ?? "?"
        }
    }

    /// Sets come back in an order of the server's.
    private func normal(_ value: DynamoDBAttributeValue) -> DynamoDBAttributeValue {
        switch value {
        case .stringSet(let values): .stringSet(values.sorted())
        case .numberSet(let values): .numberSet(values.sorted())
        case .list(let items): .list(items.map(normal))
        case .map(let members): .map(members.mapValues(normal))
        default: value
        }
    }

    @Test func everyTypeIsWrittenReadAndDeletedAsItIs() async throws {
        try await withTable { table in
            _ = try await table.connection.send(DynamoDBItemChange.insert(Self.item, keys: table.keys))
            let stored = try #require(try await read(Self.item, in: table))
            #expect(stored.mapValues(normal) == Self.item.mapValues(normal))
            // Compares every attribute, sets, lists and maps too.
            #expect(try await refusal(DynamoDBItemChange.delete(stored, keys: table.keys), in: table) == nil)
            #expect(try await read(Self.item, in: table) == nil)
        }
    }

    @Test func anItemThatSomebodyElseChangedIsNotOverwritten() async throws {
        try await withTable { table in
            let keys = table.keys
            let changed = "ConditionalCheckFailedException"
            _ = try await table.connection.send(DynamoDBItemChange.insert(Self.item, keys: keys))
            #expect(try await refusal(DynamoDBItemChange.insert(Self.item, keys: keys), in: table) == changed)

            var theirs = Self.item
            theirs["status"] = .string("closed")
            let first = try #require(try DynamoDBItemChange.update(from: Self.item, to: theirs, keys: keys))
            #expect(try await refusal(first, in: table) == nil)

            var mine = Self.item
            mine["status"] = .string("lost")
            let late = try #require(try DynamoDBItemChange.update(from: Self.item, to: mine, keys: keys))
            #expect(try await refusal(late, in: table) == changed)
            #expect(try await refusal(DynamoDBItemChange.delete(Self.item, keys: keys), in: table) == changed)

            // Another attribute of the same item is still free to change.
            var other = Self.item
            other["map"] = .map(["size": .numberSet(["4"])])
            other["nothing"] = nil
            other["added"] = .number("1E-130")
            let update = try #require(try DynamoDBItemChange.update(from: Self.item, to: other, keys: keys))
            #expect(try await refusal(update, in: table) == nil)
            let stored = try #require(try await read(Self.item, in: table))
            #expect(stored["status"] == .string("closed"))
            #expect(stored["map"] == .map(["size": .numberSet(["4"])]))
            #expect(stored["nothing"] == nil)
            #expect(stored["added"] != nil)
        }
    }

    @Test func anItemThatIsGoneIsNotMadeAgain() async throws {
        try await withTable { table in
            var edited = Self.item
            edited["status"] = .string("closed")
            let update = try #require(try DynamoDBItemChange.update(from: Self.item, to: edited, keys: table.keys))
            #expect(try await refusal(update, in: table) == "ConditionalCheckFailedException")
            #expect(try await read(Self.item, in: table) == nil)
        }
    }

    @Test func pagesOfAFilteredReadGoOnToTheEnd() async throws {
        try await withTable { table in
            for number in 1...9 {
                let item: DynamoDBItem = [
                    "name": .string("a"), "year": .string("\(number)"), "status": .string(number == 9 ? "last" : "open"),
                ]
                _ = try await table.connection.send(DynamoDBItemChange.insert(item, keys: table.keys))
            }
            var request = try DynamoDBRead(
                table: table.keys.table, key: [.init("name", .equal, .string("a"))],
                filters: [.init("status", .equal, .string("last"))], limit: 4
            ).request()
            var pages: [Int] = []
            var found: [DynamoDBItem] = []
            for _ in 0..<5 {
                let page = try await table.connection.send(request)
                pages.append(page.items.count)
                found += page.items
                #expect(page.capacityUnits != nil)
                guard let next = page.lastEvaluatedKey else { break }
                request = try request.resumed(at: next)
            }
            #expect(pages == [0, 0, 1])
            #expect(found.first?["year"] == .string("9"))
        }
    }

    @Test func everyFilterAndIndexOfTheFormIsUnderstood() async throws {
        try await withTable { table in
            _ = try await table.connection.send(DynamoDBItemChange.insert(Self.item, keys: table.keys))
            let filters: [DynamoDBRead.Filter] = [
                .init("empty", .equal, .string("")), .init("number", .less, .number("0")), .init("tags", .contains, .string("x")),
                .init("nothing", .equal, .null), .init("yes", .notEqual, .bool(false)), .init("blob", .equal, .binary(Data([0x00, 0xFF]))),
                .init("number", .between, .number(Self.number), .number("0")), .init("missing", .notExists),
                .init("a.b \"c\" #d", .beginsWith, .string("pa")), .init("map", .exists),
            ]
            let scan = DynamoDBRead(table: table.keys.table, filters: filters, isConsistent: true, limit: 10)
            #expect(try await table.connection.send(scan.request()).items.count == 1)
            let query = DynamoDBRead(
                table: table.keys.table, index: "by_status",
                key: [.init("status", .equal, .string("open")), .init("year", .beginsWith, .string("1"))], isAscending: false
            )
            #expect(try await table.connection.send(query.request()).items.count == 1)
        }
    }

    /// What the grid sends for a filter, as PartiQL and as its replacement.
    @Test func aFilterOfTheGridFindsTheSameItemsWithoutPartiQL() async throws {
        try await withTable { table in
            for (year, size) in [("1", "10"), ("2", "20"), ("3", "30")] {
                let item: DynamoDBItem = ["name": .string("a"), "year": .string(year), "size": .number(size), "note": .string("n\(year)")]
                _ = try await table.connection.send(DynamoDBItemChange.insert(item, keys: table.keys))
            }
            let clauses = [
                #""name" = 'a' AND "year" >= '2'"#, #""name" = 'a' AND begins_with("year", '3')"#, #""size" < 25"#,
                #"contains("note", '2') AND "size" = 20"#,
            ]
            for clause in clauses {
                let sql = PartiQLDialect().select(
                    from: TableRef(name: table.keys.table), whereClause: clause, orderBy: nil, limit: nil
                )
                var expected: [BerryValue] = []
                var column = 0
                for try await event in table.connection.execute(sql) {
                    switch event {
                    case .columns(let columns): column = columns.firstIndex { $0.name == "year" } ?? 0
                    case .rows(let rows): expected += rows.map { $0[column] }
                    default: break
                    }
                }
                let read = try #require(PartiQLNativeTranslation.select(sql)?.read(keys: table.keys), "\(clause)")
                let found = try await table.connection.send(read.request()).items.compactMap { item -> BerryValue? in
                    guard case .string(let year)? = item["year"] else { return nil }
                    return .text(year)
                }
                #expect(!found.isEmpty, "\(clause)")
                #expect(Set(found) == Set(expected), "\(clause)")
            }
        }
    }

    @Test func anItemOf400KBIsWrittenAndALargerOneRefused() async throws {
        try await withTable { table in
            var item: DynamoDBItem = ["name": .string("a"), "year": .string("1"), "text": .string("")]
            let room = DynamoDBItem.maximumBytes - item.approximateBytes
            item["text"] = .string(String(repeating: "x", count: room))
            #expect(item.approximateBytes == DynamoDBItem.maximumBytes)
            #expect(try await refusal(DynamoDBItemChange.insert(item, keys: table.keys), in: table) == nil)
            var edited = item
            edited["text"] = .string(String(repeating: "y", count: room))
            let update = try #require(try DynamoDBItemChange.update(from: item, to: edited, keys: table.keys))
            #expect(try await refusal(update, in: table) == nil)
            edited["year"] = .string("2")
            edited["more"] = .string("y")
            #expect(try await refusal(DynamoDBItemChange.insert(edited, keys: table.keys), in: table) == "ValidationException")
        }
    }
}
