import BerryDiagram
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Diagram loading")
struct DiagramLoaderTests {
    typealias Server = DiagramServer

    private func loader(_ server: Server, _ table: SchemaObject, driver: DriverID = .postgres) -> DiagramLoader {
        DiagramLoader(.table(table), session: server.session(driver: driver), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
    }

    /// Starts the loader and waits for the reading it ends with.
    private func reading(_ loader: DiagramLoader) async throws -> DiagramReading {
        let (ended, end) = AsyncStream.makeStream(of: DiagramReading.self)
        loader.onEnd = { end.yield($0) }
        loader.start()
        return try await within { await ended.first { _ in true } }!
    }

    private func names(_ reading: DiagramReading) -> [String] { reading.model.tables.map(\.ref.name) }

    private func lines(_ reading: DiagramReading) -> [String] {
        let shown = Set(reading.model.tables.map(\.id))
        return reading.model.relationships.filter { shown.contains($0.parent) }
            .map { "\($0.constraint.source.name) > \($0.constraint.target.name)" }.sorted()
    }

    // MARK: What is read

    @Test func aTableIsReadWithItsNeighboursAndTheKeysBetweenThem() async throws {
        let server = Server.shop()
        let reading = try await reading(loader(server, Server.object("orders")))

        #expect(names(reading) == ["orders", "addresses", "customers", "order_items"])
        #expect(lines(reading) == [
            "addresses > customers", "order_items > orders", "orders > addresses", "orders > customers",
        ])
        #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
        // The key to a table that is not shown still marks its column.
        let items = try #require(reading.model.tables.last)
        #expect(items.columns.filter(\.isForeignKey).map(\.name) == ["order_id", "product_id"])
        #expect(reading.interruption == nil)
        #expect(reading.omittedTableCount == 0)
    }

    /// On production nothing but the tables shown is read, and on no engine
    /// does the connection a person works on get a call.
    @Test func onlyTheTablesShownAreReadAndNeverOnThePersonsConnection() async throws {
        let server = Server.shop()
        let loader = DiagramLoader(
            .table(Server.object("orders")), session: server.session(isProduction: true),
            reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        _ = try await reading(loader)

        let shown = ["orders", "addresses", "customers", "order_items"].map { TableRef(database: "public", name: $0) }
        #expect(server.reads == [
            .connect, .keys(.touching([shown[0]]), database: "shop"), .keys(.from(shown), database: "shop"),
            .details(shown, database: "shop"),
        ])
        #expect(!server.calls.contains { $0.connection == Server.own })
    }

    @Test func aTableWithManyNeighboursShowsFortyAndCountsTheRest() async throws {
        let server = Server.hub(children: 300)
        let reading = try await reading(loader(server, Server.object("hub")))

        #expect(names(reading) == ["hub"] + (1...40).map { "child_" + String(format: "%03d", $0) })
        #expect(reading.omittedTableCount == 260)
    }

    // MARK: A schema

    private static let schema = DiagramSubject.schema("public", name: "public", catalog: nil)

    private func loader(ofSchemaOn server: Server, isProduction: Bool = false) -> DiagramLoader {
        DiagramLoader(Self.schema, session: server.session(isProduction: isProduction), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
    }

    /// Names, then keys, then the columns of fifty tables at a time, on
    /// production too, and nothing before a person opens it.
    @Test func aSchemaIsReadInPortions() async throws {
        let server = Server.large(tables: 120)
        let loader = loader(ofSchemaOn: server, isProduction: true)
        #expect(server.calls.isEmpty)
        let reading = try await reading(loader)
        #expect(reading.root == nil && reading.interruption == nil && reading.model.tables.count == 120)
        #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
        let scope = SchemaScope.schemas(["public"])
        #expect(Array(server.reads.prefix(3)) == [.connect, .names(scope, database: "shop"), .keys(.inScope(scope), database: "shop")])
        let portions = server.reads.dropFirst(3).map { if case .details(let tables, _) = $0 { tables.count } else { 0 } }
        #expect(portions == [50, 50, 20])
        #expect(!server.calls.contains { $0.connection == Server.own })
    }

    @Test func aStoppedSchemaKeepsWhatWasRead() async throws {
        let server = Server.large(tables: 120)
        let loader = loader(ofSchemaOn: server)
        var ended: DiagramReading?
        loader.onEnd = { ended = $0 }
        server.ignore([.details])
        loader.start()
        await server.waitUntilIgnoring()
        #expect(loader.progress == .portion(0, of: 120))
        server.answerWaiting()
        await server.waitUntilIgnoring()
        #expect(loader.progress == .portion(50, of: 120))
        loader.stop()
        let reading = try #require(ended)
        #expect(reading.interruption == .stopped && reading.model.tables.count == 120)
        #expect(reading.model.tables.count { $0.state == .loaded } == 50)
        #expect(reading.model.tables.count { $0.state == .failed("Columns not read") } == 70)
        server.answer()
    }

    /// The names are there before the keys are.
    @Test func aSchemaStoppedAtItsKeysHasTheNames() async throws {
        let server = Server.large(tables: 30)
        server.ignore([.inScope])
        let loader = loader(ofSchemaOn: server)
        var ended: DiagramReading?
        loader.onEnd = { ended = $0 }
        loader.start()
        await server.waitUntilIgnoring()
        loader.stop()
        #expect(ended?.model.tables.count == 30 && ended?.interruption == .stopped)
        server.answer()
    }

    @Test func aSchemaBeyondTheLimitIsCountedAndNotRead() async throws {
        let server = Server.large(tables: 201)
        let reading = try await reading(loader(ofSchemaOn: server))
        #expect(reading.tablesToChoose.count == 201 && reading.groups.values.reduce(0) { $0 + $1.tables.count } == 201)
        // No columns: what is shown is the groups.
        let scope = SchemaScope.schemas(["public"])
        #expect(server.reads == [.connect, .names(scope, database: "shop"), .keys(.inScope(scope), database: "shop")])
        #expect(try await self.reading(loader(ofSchemaOn: Server.large(tables: 200))).model.tables.count == 200)
    }

    @Test func theGroupsOfALargeSchemaAreItsAreas() async throws {
        let reading = try await reading(loader(ofSchemaOn: Server.large(tables: 210)))
        let names = reading.model.tables.map(\.ref.name)
        #expect(names.count == 9 && names.prefix(8).allSatisfy { $0.hasSuffix("_* · 25 tables") } && names.last == "billing2_* · 10 tables")
        #expect(reading.model.tables.allSatisfy { $0.state == .group })
        // One key leads from each area to the next one.
        #expect(reading.model.relationships.allSatisfy { $0.keyCount == .init(there: 1) } && !reading.model.relationships.isEmpty)
    }

    /// Without keys and with names that have nothing in common there is
    /// nothing to group by.
    @Test func tablesWithoutGroupsAreAListOfNames() async throws {
        let tables = (0..<201).map { index in
            Server.table(String(index, radix: 26).map { String(UnicodeScalar(97 + UInt8($0.hexDigitValue ?? 25))) }.joined() + "\(index)", columns: ["id"])
        }
        let reading = try await reading(loader(ofSchemaOn: Server(tables: tables, keys: [])))
        #expect(reading.tablesToChoose.count == 201 && reading.groups.isEmpty && reading.model.tables.isEmpty)
    }

    /// Three tables that begin alike among hundreds are no overview.
    @Test func fewGroupedTablesAreAListOfNames() async throws {
        let loose = (0..<300).map { index in Server.table("\(UnicodeScalar(97 + UInt8(index % 26)))x\(index)", columns: ["id"]) }
        let logs = ["log_a", "log_b", "log_c"].map { Server.table($0, columns: ["id"]) }
        let reading = try await reading(loader(ofSchemaOn: Server(tables: loose + logs, keys: [])))
        #expect(reading.tablesToChoose.count == 303 && reading.groups.isEmpty && reading.model.tables.isEmpty)
        #expect(reading.tablesToChoose.prefix(3).map(\.name) == ["ax0", "ax26", "ax52"])
    }

    /// The names are there before the groups are.
    @Test func aLargeSchemaStoppedAtItsKeysHasTheNames() async throws {
        let server = Server.large(tables: 210)
        server.ignore([.inScope])
        let loader = loader(ofSchemaOn: server)
        var ended: DiagramReading?
        loader.onEnd = { ended = $0 }
        loader.start()
        await server.waitUntilIgnoring()
        loader.stop()
        #expect(ended?.tablesToChoose.count == 210 && ended?.groups.isEmpty == true && ended?.interruption == .stopped)
        server.answer()
    }

    /// A table of another schema has its own keys read too.
    @Test func aSchemaCanGetTablesOfAnotherOne() async throws {
        let server = Server.shop()
        let rates = TableRef(database: "tax", name: "rates")
        server.add(Server.table("rates", schema: "tax"), keys: [
            ForeignKeyConstraint(source: rates, target: TableRef(database: "public", name: "orders"), name: "k", ordinal: 0,
                                 pairs: [.init(column: "id", referencedColumn: "id")], isEnforced: true, isValidated: true),
        ])
        let loader = loader(ofSchemaOn: server)
        var first = try await reading(loader)
        #expect(names(first) == ["addresses", "customers", "order_items", "orders", "products", "secrets"])
        #expect(lines(first).count == 5)
        first.remove(DiagramNodeID(TableRef(database: "public", name: "secrets")))
        let second = try await reading(loader, first.choice, childrenOf: TableRef(database: "public", name: "orders"))
        #expect(names(second) == ["addresses", "customers", "order_items", "orders", "products", "rates"])
        #expect(lines(second).contains("rates > orders"))
    }

    // MARK: Tables that a person chose

    private func reading(_ loader: DiagramLoader, _ choice: DiagramChoice, childrenOf parent: TableRef? = nil) async throws -> DiagramReading {
        let (ended, end) = AsyncStream.makeStream(of: DiagramReading.self)
        loader.onEnd = { end.yield($0) }
        loader.start(choice, addingChildrenOf: parent)
        return try await within { await ended.first { _ in true } }!
    }

    /// Nothing else is read of the server, and nothing at all of a table that
    /// was taken off.
    @Test func whatWasAddedIsReadAndWhatWasTakenOffIsNot() async throws {
        let server = Server.shop()
        let loader = DiagramLoader(
            .table(Server.object("orders")), session: server.session(isProduction: true),
            reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        var first = try await reading(loader)
        first.remove(DiagramNodeID(TableRef(database: "public", name: "addresses")))
        #expect(names(first) == ["orders", "customers", "order_items"])
        #expect(lines(first) == ["order_items > orders", "orders > customers"])

        var choice = first.choice
        choice.add([TableRef(database: "public", name: "products")])
        let calls = server.reads.count
        let second = try await reading(loader, choice)
        let shown = ["orders", "customers", "order_items", "products"].map { TableRef(database: "public", name: $0) }
        #expect(names(second) == shown.map(\.name))
        #expect(lines(second) == ["order_items > orders", "order_items > products", "orders > customers"])
        #expect(Array(server.reads.dropFirst(calls)) == [
            .keys(.touching([shown[0]]), database: "shop"), .keys(.from(shown), database: "shop"), .details(shown, database: "shop"),
        ])
        #expect(second.choice == choice && second.omittedTables.isEmpty)
        // Chosen again, it is back.
        choice.add([TableRef(database: "public", name: "addresses")])
        #expect(names(try await reading(loader, choice)) == ["orders", "addresses", "customers", "order_items", "products"])
    }

    @Test func theTablesThatReferToAnotherOneAreFound() async throws {
        let server = Server.shop()
        let loader = loader(server, Server.object("orders"))
        let products = TableRef(database: "public", name: "products")
        var choice = DiagramChoice()
        choice.add([products])
        #expect(names(try await reading(loader, choice, childrenOf: products)) == ["orders", "addresses", "customers", "order_items", "products"])

        let other = self.loader(server, Server.object("products"))
        let items = TableRef(database: "public", name: "order_items")
        #expect(names(try await reading(other)) == ["products", "order_items"])
        // `order_items` refers to `orders`, and nothing refers to it.
        let none = try await reading(other, DiagramChoice(), childrenOf: items)
        #expect(names(none) == ["products", "order_items"] && none.furtherChildCount == 0)
    }

    @Test func fortyMoreAreAddedAtATime() async throws {
        let server = Server.hub(children: 100)
        let loader = loader(server, Server.object("hub"))
        let hub = TableRef(database: "public", name: "hub")
        var reading = try await reading(loader, DiagramChoice(), childrenOf: hub)
        #expect(reading.model.tables.count == 81)
        #expect(reading.omittedTables.map(\.name) == (81...100).map { "child_" + String(format: "%03d", $0) })
        #expect(reading.furtherChildCount == 20)
        // One that is taken off makes no room for another.
        reading.remove(DiagramNodeID(TableRef(database: "public", name: "child_001")))
        reading = try await self.reading(loader, reading.choice)
        #expect(reading.model.tables.count == 80 && reading.omittedTableCount == 20)
        reading = try await self.reading(loader, reading.choice, childrenOf: hub)
        #expect(reading.model.tables.count == 101 && reading.omittedTableCount == 0 && reading.furtherChildCount == 0)
    }

    @Test func parentsComeBeforeChildrenAndNoTableTwice() {
        let keys = [
            Server.key("a_child", "t_id", to: "t"), Server.key("t", "z_id", to: "z_parent"),
            Server.key("t", "other_z_id", to: "z_parent"), Server.key("t", "parent_id", to: "t"),
            Server.key("z_parent", "t_id", to: "t"), Server.key("t", "hidden_id", to: nil),
        ]
        let neighbours = DiagramModelBuilder.neighbours(of: TableRef(database: "public", name: "t"), in: keys)
        #expect(neighbours.map(\.name) == ["z_parent", "a_child"])
    }

    /// `events` is partitioned, and `event_notes` refers to it as a whole.
    @Test func aKeyThatPostgresListsForAPartitionIsDrawnToItsDeclaredParentOnly() async throws {
        let copy = ForeignKeyConstraint(
            source: TableRef(database: "public", name: "event_notes"), target: TableRef(database: "public", name: "events_2026"),
            name: "event_notes_event_id_fkey1", ordinal: 0, pairs: [.init(column: "event_id", referencedColumn: "id")],
            isEnforced: true, isValidated: true
        )
        let declared = [Server.key("event_notes", "event_id", to: "events"), Server.key("events", "place_id", to: "event_notes")]
        let server = DiagramServer(["shop": .init(
            tables: [
                Server.table("events", columns: ["id", "place_id"]), Server.table("events_2026"),
                Server.table("event_notes", columns: ["id", "event_id"]),
            ], keys: declared, copies: [copy]
        )], home: "shop")

        let reading = try await reading(loader(server, Server.object("events_2026")))

        #expect(names(reading) == ["events_2026", "event_notes", "events"])
        #expect(lines(reading) == ["event_notes > events", "events > event_notes"])
        #expect(reading.model.tables.allSatisfy { $0.state == .loaded })
        #expect(reading.partitionedRoot == "events")

        // Two keys on the same column are two keys, whatever they refer to.
        let both = DiagramModelBuilder.merge(touching: [copy], own: [copy, declared[0]])
        #expect(both.keys == [copy, declared[0]])
        #expect(both.partitionedParents.isEmpty)
    }

    /// SQL Server lists the key and does not name the parent. All such keys
    /// have the same empty name in its place, and are not joined by a card.
    @Test func parentsThatTheServerDoesNotNameAreCountedAndGetNoCard() async throws {
        let server = DiagramServer(
            tables: [Server.table("t", columns: ["id", "a_id", "b_id"])],
            keys: [Server.key("t", "a_id", to: nil), Server.key("t", "b_id", to: nil)]
        )
        let reading = try await reading(loader(server, Server.object("t")))

        #expect(names(reading) == ["t"])
        #expect(reading.unnamedParentCount == 2)
        #expect(reading.model.tables[0].columns.map(\.isForeignKey) == [false, true, true])
    }

    /// MySQL names the parent of a key to an account that may not read it.
    /// On PostgreSQL the catalog hides nothing, so the table is gone.
    @Test(arguments: [(DriverID.mysql, DiagramTableState.noAccess), (.postgres, .missing)])
    func aTableWithoutColumnsKeepsItsCardAndItsLines(driver: DriverID, state: DiagramTableState) async throws {
        let server = DiagramServer(tables: Server.shopTables.filter { $0.ref.name != "customers" }, keys: Server.shopKeys)
        let reading = try await reading(loader(server, Server.object("orders"), driver: driver))

        #expect(reading.model.tables.first { $0.ref.name == "customers" }?.state == state)
        #expect(lines(reading).contains("orders > customers"))
        #expect(reading.interruption == nil)
    }

    @Test func aTableThatWasDroppedIsMissingOnEveryEngine() async throws {
        let server = DiagramServer(tables: [], keys: [])
        let reading = try await reading(loader(server, Server.object("orders"), driver: .mysql))
        #expect(reading.model.tables.map(\.state) == [.missing])
    }

    /// What the real reader for SQLite finds in a file made with `statements`.
    private func sqliteReading(of table: String, after statements: [String]) async throws -> DiagramReading {
        let path = NSTemporaryDirectory() + "berrydb-diagram-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try await SQLiteDriver().connect(.sqlite(path: path))
        for sql in statements {
            for try await _ in connection.execute(sql) {}
        }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: .sqlite(path: path), connection: connection,
            capabilities: Capabilities(), dialect: SQLiteDialect(), driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
        let connections = MetadataConnections(purpose: .diagram, driverType: { _ in SQLiteDriver.self })
        let loader = DiagramLoader(
            .table(Server.object(table, schema: nil)), session: session, reader: DiagramReader(connections: connections, limit: .seconds(600))
        )
        let reading = try await reading(loader)
        await connections.closeAll()
        await connection.close()
        return reading
    }

    /// SQLite keeps the spelling of the REFERENCES clause.
    @Test func aKeyThatSpellsItsParentInOtherLettersStillHasALine() async throws {
        let reading = try await sqliteReading(of: "customers", after: [
            "CREATE TABLE customers (ID INTEGER PRIMARY KEY, name TEXT)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES CUSTOMERS(iD))",
        ])
        #expect(names(reading) == ["customers", "orders"])
        #expect(lines(reading) == ["orders > customers"])
        #expect(reading.model.relationships.first?.constraint.pairs == [.init(column: "customer_id", referencedColumn: "ID")])
        #expect(reading.model.tables.map { $0.columns.map(\.isNullable) } == [[false, true], [false, true]])
    }

    /// An integer primary key is the ID of the row, which is never NULL. With
    /// DESC after it, it is an ordinary column that can be
    /// (https://www.sqlite.org/lang_createtable.html#rowid).
    @Test(arguments: [
        ("CREATE TABLE t (id INTEGER PRIMARY KEY REFERENCES p(id))", false),
        ("CREATE TABLE t (id integer REFERENCES p(id), PRIMARY KEY (id DESC))", false),
        ("CREATE TABLE t (id INTEGER PRIMARY KEY DESC REFERENCES p(id))", true),
        ("CREATE TABLE t (id INTEGER PRIMARY KEY DESC REFERENCES p(id)) WITHOUT ROWID", false),
        ("CREATE TABLE t (id INT PRIMARY KEY REFERENCES p(id))", true),
        ("CREATE TABLE t (id INTEGER REFERENCES p(id), part INTEGER, PRIMARY KEY (id, part))", true),
    ])
    func onlyAPrimaryKeyOfSQLiteThatIsTheRowIDIsNeverNull(sql: String, isNullable: Bool) async throws {
        let reading = try await sqliteReading(of: "t", after: ["CREATE TABLE p (id INTEGER PRIMARY KEY)", sql])
        #expect(reading.model.tables.first?.columns.first?.isNullable == isNullable)
        #expect(reading.model.relationships.first?.cardinality.parent == (isNullable ? .zeroOrOne : .exactlyOne))
    }

    // MARK: Databases

    /// Both diagrams read at the same time on one connection.
    @Test func twoDatabasesOfOneServerAreNotMixedUp() async throws {
        let server = DiagramServer([
            "one": .init(tables: Server.shopTables, keys: Server.shopKeys),
            "two": .init(tables: [Server.table("orders"), Server.table("stores")], keys: [Server.key("orders", "store_id", to: "stores")]),
        ], home: "one", namesCarryDatabase: false)
        let session = server.session(driver: .sqlserver)
        let reader = DiagramReader(connections: Server.connections(), limit: .seconds(600))
        let first = DiagramLoader(.table(Server.object("orders", catalog: "one")), session: session, reader: reader)
        let second = DiagramLoader(.table(Server.object("orders", catalog: "two")), session: session, reader: reader)

        async let one = reading(first)
        async let two = reading(second)

        #expect(try await names(one) == ["orders", "addresses", "customers", "order_items"])
        #expect(try await names(two) == ["orders", "stores"])
        #expect(server.reads.count { $0 == .connect } == 1)
        // The reference of a listed table has the database, and a key's has not.
        #expect(server.reads.contains(.keys(.touching([TableRef(database: "public", name: "orders")]), database: "two")))
    }

    @Test func aDatabaseTheServerRefusesIsNamed() async throws {
        let server = DiagramServer([:], home: "one", namesCarryDatabase: false, closedDatabases: ["two"])
        let reading = try await reading(loader(server, Server.object("orders", catalog: "two"), driver: .sqlserver))
        #expect(reading.interruption == .failed("The server did not allow reading the database two: USE is not allowed"))
    }

    // MARK: Stopping

    /// The server never answers and ignores the request to cancel.
    @Test(arguments: [Server.Step.connect, .touching, .from, .details])
    func stopEndsTheReadingWhileTheServerIsSilent(step: Server.Step) async throws {
        let server = Server.shop()
        server.ignore([step])
        let session = server.session()
        let reader = DiagramReader(connections: Server.connections(), limit: .seconds(600))
        let loader = DiagramLoader(.table(Server.object("orders")), session: session, reader: reader)
        loader.start()
        try await within { await server.waitUntilIgnoring() }

        loader.stop()

        #expect(loader.progress == nil)
        let stopped = try #require(loader.reading)
        #expect(stopped.interruption == .stopped)
        #expect(stopped.model.tables.allSatisfy { $0.state == .failed("Columns not read") })
        #expect(names(stopped).count == (step == .connect || step == .touching ? 1 : 4))
        #expect(lines(stopped).count == (step == .details ? 4 : step == .from ? 3 : 0))

        // The next reading does not wait for the abandoned one.
        if step == .connect { server.answer() } else { server.ignore([]) }
        let again = try await reading(loader)
        #expect(again.interruption == nil)
        #expect(server.reads.count { $0 == .connect } == 2)
        #expect(server.reads.count { $0 == .cancel } == (step == .connect ? 0 : 1))
        server.answer()
    }

    @Test func aReadThatTakesTooLongIsGivenUp() async throws {
        let server = Server.shop()
        server.ignore([.touching])
        let reader = DiagramReader(connections: Server.connections(), limit: .milliseconds(30))
        let loader = DiagramLoader(.table(Server.object("orders")), session: server.session(), reader: reader)

        let reading = try await reading(loader)

        #expect(reading.interruption == .failed("The server did not answer within 0 seconds."))
        #expect(names(reading) == ["orders"])
        #expect(server.reads.contains(.cancel))
        server.answer()
    }

    @Test func aLostConnectionKeepsWhatWasReadAndTheNextReadingConnectsAgain() async throws {
        let server = Server.shop()
        server.fail(.details, with: DriverError.connectionLost("the server closed the connection"))
        let loader = loader(server, Server.object("orders"))

        let broken = try await reading(loader)
        #expect(names(broken).count == 4)
        #expect(lines(broken).count == 4)
        guard case .failed(let reason)? = broken.interruption else {
            Issue.record("the reading did not fail")
            return
        }
        #expect(reason.contains("the server closed the connection"))

        server.fail(.details, with: nil)
        let again = try await reading(loader)
        #expect(again.interruption == nil)
        #expect(server.reads.count { $0 == .connect } == 2)
    }

    @Test func aCancelledReadingEndsWithoutAResult() async throws {
        let server = Server.shop()
        server.ignore([.touching])
        let loader = loader(server, Server.object("orders"))
        loader.onEnd = { _ in Issue.record("a closed diagram got a reading") }
        loader.start()
        try await within { await server.waitUntilIgnoring() }

        loader.cancel()
        try await within { await server.waitUntil { $0.contains { $0.call == .cancel } } }
        server.answer()
        try await within { await server.waitUntil { $0.contains { $0.call == .close } } }

        #expect(loader.reading == nil)
    }

    // MARK: The workspace

    private func workspace(_ server: Server, driver: DriverID = .postgres) throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.diagramConnections = Server.connections()
        vm.diagramReader = DiagramReader(connections: vm.diagramConnections, limit: .seconds(600))
        vm.session = server.session(driver: driver)
        return vm
    }

    /// The pass of a schema harvest holds the catalog connection from its
    /// first statement to its last.
    @Test func aDiagramDoesNotWaitForAHarvest() async throws {
        let server = Server.shop()
        let vm = try workspace(server)
        let session = try #require(vm.session)
        let catalog = MetadataConnections(driverType: { _ in HeldDriver.self })
        let harvest = Task { try await catalog.connection(for: session) }

        let loader = try #require(vm.makeDiagramLoader(for: .table(Server.object("orders"))))
        #expect(try await reading(loader).interruption == nil)
        #expect(vm.diagramConnections !== vm.metadataConnections)

        harvest.cancel()
        HeldDriver.release()
        await catalog.closeAll()
    }

    @Test func theConnectionClosesWithTheLastDiagramAndTheNextOneOpensAnother() async throws {
        let server = Server.shop()
        let vm = try workspace(server)
        let first = try #require(vm.makeDiagramLoader(for: .table(Server.object("orders"))))
        let second = try #require(vm.makeDiagramLoader(for: .table(Server.object("customers"))))
        _ = try await reading(first)
        _ = try await reading(second)

        vm.closeDiagramLoader(first)
        #expect(vm.diagramRelease == nil)
        vm.closeDiagramLoader(second)
        try await within { await server.waitUntil { $0.contains { $0.call == .close } } }

        let third = try #require(vm.makeDiagramLoader(for: .table(Server.object("orders"))))
        #expect(try await reading(third).interruption == nil)
        #expect(server.reads.count { $0 == .connect } == 2)
        #expect(server.reads.count { $0 == .close } == 1)
    }

    @Test func disconnectingEndsTheReadingAndClosesTheConnection() async throws {
        let server = Server.shop()
        let vm = try workspace(server)
        let session = try #require(vm.session)
        server.ignore([.from])
        let loader = try #require(vm.makeDiagramLoader(for: .table(Server.object("orders"))))
        loader.start()
        try await within { await server.waitUntilIgnoring() }

        vm.disconnect()
        #expect(loader.progress == nil)
        #expect(vm.diagramLoaders.isEmpty)
        server.answer()
        try await within { await server.waitUntil { $0.contains { $0.connection == 1 && $0.call == .close } } }
        await #expect(throws: CancellationError.self) { _ = try await vm.diagramConnections.connection(for: session) }
    }

    @Test func onlyATableOfAnEngineWithForeignKeysHasADiagram() throws {
        for (driver, expected) in [
            (DriverID.postgres, true), (.mysql, true), (.sqlserver, true), (.sqlite, true), (.libsql, true), (.dynamodb, false),
        ] {
            let vm = try workspace(Server.shop(), driver: driver)
            #expect((vm.makeDiagramLoader(for: .table(Server.object("orders"))) != nil) == expected, "\(driver.rawValue)")
        }
        let vm = try workspace(Server.shop())
        #expect(vm.makeDiagramLoader(for: .table(SchemaObject(kind: .view, name: "v", database: "public"))) == nil)
        vm.session = nil
        #expect(vm.makeDiagramLoader(for: .table(Server.object("orders"))) == nil)
    }
}

/// Never finishes connecting until it is released.
private struct HeldDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Held"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = TestSQLDialect()
    private static let (released, end) = AsyncStream.makeStream(of: Void.self)

    static func release() { end.finish() }

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        for await _ in Self.released {}
        throw DriverError.notConnected
    }
}
