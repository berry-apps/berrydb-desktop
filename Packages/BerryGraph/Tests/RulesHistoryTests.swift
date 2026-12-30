import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// Rules that change between two passes, from the catalog to the entries of
/// the history.
@Suite("Harvest of changed rules")
struct RulesHistoryTests {
    private let profile = UUID()
    private let table = TableRef(database: "shop", name: "t0")

    private func check(_ text: String) -> TableRules {
        TableRules(constraints: [.init(name: "positive", kind: .check, definition: text)])
    }

    private struct Harvest {
        let fake: RulesIntrospector
        let store: BerryStore
        let coordinator: HarvestCoordinator
        let landings: Landings
        var reader: GraphReader { GraphReader(store: store) }
    }

    private func make(tables: Int) async throws -> Harvest {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: tables)
        await fake.gate.open()
        let store = try BerryStore(path: ":memory:")
        let landings = Landings()
        let coordinator = HarvestCoordinator(
            store: store, introspector: { _ in fake }, onRulesRead: { _ in await landings.add() }
        )
        return Harvest(fake: fake, store: store, coordinator: coordinator, landings: landings)
    }

    private func read(_ harvest: Harvest, landing: Int) async throws {
        _ = await harvest.coordinator.request(.userAction, for: profile)
        try await waitUntil { await harvest.landings.count == landing }
    }

    @Test func aChangedCheckIsAnEntryWithBothTexts() async throws {
        let harvest = try await make(tables: 3)
        harvest.fake.rules = [table: check("total > 0")]
        try await read(harvest, landing: 1)
        #expect(try harvest.reader.changeMarks(profileID: profile).map(\.rulesChanged) == [0])

        harvest.fake.rules = [table: check("total >= 0")]
        try await read(harvest, landing: 2)
        let marks = try harvest.reader.changeMarks(profileID: profile)
        #expect(marks.map(\.rulesChanged) == [1, 0])
        let id = try #require(marks.first?.id)
        let page = try harvest.reader.changes(profileID: profile, of: id, from: nil, limit: 10)
        #expect(page.entries.map(\.kind) == [.rulesChanged] && page.entries.map(\.name) == ["t0"])
        #expect(page.entries.first?.rules?.first?.facts.first?.before == "total > 0")
        #expect(page.entries.first?.rules?.first?.facts.first?.after == "total >= 0")
        let other = SchemaObjectKey(database: "shop", name: "t1", kind: "table")
        #expect(try harvest.reader.changes(profileID: profile, of: id, only: other, from: nil, limit: 10).entries.isEmpty)
        #expect(try harvest.reader.changeMarks(profileID: profile, of: other).count == 1)
    }

    /// Read as on another engine, the bracket in the first string would end
    /// the array, and the spaces in the second one would not count.
    @Test func aStringBehindABracketInAStringIsAnEntry() async throws {
        let harvest = try await make(tables: 1)
        try harvest.store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        let (old, new) = (" SELECT ARRAY['a]'::text, 'b  c'::text] AS x;", " SELECT ARRAY['a]'::text, 'b c'::text] AS x;")
        harvest.fake.rules = [table: TableRules(viewText: old)]
        try await read(harvest, landing: 1)
        harvest.fake.rules = [table: TableRules(viewText: new)]
        try await read(harvest, landing: 2)
        let marks = try harvest.reader.changeMarks(profileID: profile)
        #expect(marks.map(\.rulesChanged) == [1, 0])
        let id = try #require(marks.first?.id)
        let changes = try harvest.reader.changes(profileID: profile, of: id, from: nil, limit: 10).entries.first?.rules
        #expect(changes?.map(\.part) == [.viewQuery])
        let fact = changes?.first?.facts.first
        #expect(fact?.before == old && fact?.after == new)
    }

    private func view(_ query: String, _ release: String) -> TableRules {
        var rules = TableRules(viewText: query)
        rules.viewRelease = release
        return rules
    }

    /// PostgreSQL 16 leaves out the relation that 15 writes in front of each
    /// column of a view on one table. Another column is a change all the same.
    @Test func anUpgradeOfTheServerIsNoChangeOfAView() async throws {
        let old = view(" SELECT t.id\n   FROM public.t;", "14")
        for (query, counts) in [(" SELECT id\n   FROM public.t;", [0]), (" SELECT code\n   FROM public.t;", [1, 0])] {
            let harvest = try await make(tables: 1)
            try harvest.store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
            harvest.fake.rules = [table: old]
            try await read(harvest, landing: 1)
            let new = view(query, "16")
            harvest.fake.rules = [table: new]
            try await read(harvest, landing: 2)
            #expect(try harvest.reader.rules(profileID: profile, of: table) == new)
            let marks = try harvest.reader.changeMarks(profileID: profile)
            #expect(marks.map(\.rulesChanged) == counts, "\(query)")
            let id = try #require(marks.first?.id)
            let entries = try harvest.reader.changes(profileID: profile, of: id, from: nil, limit: 10).entries
            let queries = entries.flatMap { $0.rules ?? [] }.flatMap(\.facts).map(\.after)
            #expect(queries == (counts.count == 1 ? [] : [query]))
        }
    }

    /// Recorded where the engine is not known, and read where it is.
    @Test func aCountedEntryHasALineAlsoWhereItsEngineReadsBothAlike() async throws {
        let (old, new) = (view(" SELECT t.id\n   FROM public.t;", "14"), view(" SELECT id\n   FROM public.t;", "16"))
        let harvest = try await make(tables: 1)
        harvest.fake.rules = [table: old]
        try await read(harvest, landing: 1)
        harvest.fake.rules = [table: new]
        try await read(harvest, landing: 2)
        try harvest.store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        let marks = try harvest.reader.changeMarks(profileID: profile)
        #expect(marks.map(\.rulesChanged) == [1, 0])
        let id = try #require(marks.first?.id)
        let changes = try harvest.reader.changes(profileID: profile, of: id, from: nil, limit: 10).entries.first?.rules
        let fact = changes?.first?.facts.first
        #expect(changes?.map(\.part) == [.viewQuery] && fact?.before == old.viewText && fact?.after == new.viewText)
    }

    @Test func aPageEndsBetweenRulesAndGoesOnThere() async throws {
        let harvest = try await make(tables: 5)
        let refs = (0..<5).map { TableRef(database: "shop", name: "t\($0)") }
        harvest.fake.rules = Dictionary(uniqueKeysWithValues: refs.map { ($0, check("a > 0")) })
        try await read(harvest, landing: 1)
        // Two of these are more than a page holds.
        let long = "a > " + String(repeating: "1", count: GraphReader.maximumRulesBytes * 2 / 3)
        harvest.fake.rules = Dictionary(uniqueKeysWithValues: refs.enumerated().map { ($1, check($0 < 3 ? long : "a > 1")) })
        try await read(harvest, landing: 2)
        for (limit, expected) in [(2, 4), (100, 3)] {
            var names: [String] = []
            var pages = 0
            var since: String? = "id:2"
            while let cursor = since, pages < 10 {
                let page = try harvest.reader.changes(profileID: profile, since: cursor, limit: limit)
                names += page.entries.map(\.name)
                since = page.nextSince
                pages += 1
                #expect(cursor.count <= 64)
            }
            #expect(names == refs.map(\.name) && pages == expected, "\(limit): \(names) in \(pages)")
        }
        #expect(throws: GraphReader.InvalidChangeCursor.self) {
            try harvest.reader.changes(profileID: profile, since: "id:2:dx", limit: 5)
        }
    }
}

private let rulesHistoryServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Harvest of changed rules on servers", .serialized, .enabled(if: !rulesHistoryServers.isEmpty))
struct RulesHistoryServerTests {
    private static let schema = "bd_rules_history"

    @Test(arguments: rulesHistoryServers)
    func aDeleteRuleACheckAndAViewAreRecordedOnce(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: "rules", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let s = Self.schema
        let drop = switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(s) CASCADE"]
        case .sqlserver: [
            "DROP VIEW IF EXISTS \(s).big", "DROP TABLE IF EXISTS \(s).orders", "DROP TABLE IF EXISTS \(s).buyer", "DROP SCHEMA IF EXISTS \(s)",
        ]
        default: ["DROP DATABASE IF EXISTS \(s)"]
        }
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }
        do {
            try await exec(drop + [
                "CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(s)",
                "CREATE TABLE \(s).buyer (shop int NOT NULL, id int NOT NULL, PRIMARY KEY (shop, id))",
                """
                CREATE TABLE \(s).orders (id int NOT NULL PRIMARY KEY, shop int, buyer int, total int,
                    CONSTRAINT positive CHECK (total > 0), CONSTRAINT orders_buyer FOREIGN KEY (shop, buyer) REFERENCES \(s).buyer (shop, id))
                """,
                "CREATE VIEW \(s).big AS SELECT id FROM \(s).orders WHERE total > 10",
            ])
            let store = try BerryStore(path: ":memory:")
            let profile = UUID()
            try store.saveSchemaScope(profileID: profile, selectedSchemas: [s], now: Date())
            let landings = Landings()
            let introspector = session.connection.introspector
            let coordinator = HarvestCoordinator(
                store: store, introspector: { _ in introspector }, onRulesRead: { _ in await landings.add() }
            )
            let reader = GraphReader(store: store)
            let first = await coordinator.request(.userAction, for: profile)
            guard case .updated = first else {
                Issue.record("the schema was not read: \(first)")
                try? await exec(drop)
                await manager.close(session.id)
                return
            }
            try await waitUntil { await landings.count == 1 }
            #expect(try reader.changeMarks(profileID: profile).map(\.rulesChanged) == [0])

            try await exec([
                "ALTER TABLE \(s).orders DROP CONSTRAINT positive",
                "ALTER TABLE \(s).orders ADD CONSTRAINT positive CHECK (total > 5)",
                "ALTER TABLE \(s).orders DROP CONSTRAINT orders_buyer",
                """
                ALTER TABLE \(s).orders ADD CONSTRAINT orders_buyer FOREIGN KEY (shop, buyer)
                    REFERENCES \(s).buyer (shop, id) ON DELETE CASCADE
                """,
                "CREATE OR \(driver == .sqlserver ? "ALTER" : "REPLACE") VIEW \(s).big AS SELECT id FROM \(s).orders WHERE total > 20",
            ])
            _ = await coordinator.request(.userAction, for: profile)
            try await waitUntil { await landings.count == 2 }
            let marks = try reader.changeMarks(profileID: profile)
            #expect(marks.map(\.rulesChanged) == [2, 0], "\(marks)")
            let entries = try reader.changes(profileID: profile, of: try #require(marks.first?.id), from: nil, limit: 50).entries
            let changes = entries.flatMap { $0.rules ?? [] }
            let found = changes.map { "\($0.part.rawValue) \($0.kind.rawValue) \($0.facts.map(\.name).joined(separator: "+"))" }
            #expect(Set(found) == ["check changed definition", "foreign_key changed on_delete", "view_query changed definition"], "\(entries)")
            let key = changes.first { $0.part == .foreignKey }
            #expect(key?.facts.first?.after == "CASCADE" && key?.relation == "(shop, buyer) -> \(s).buyer (shop, id)")
            #expect(changes.first { $0.part == .viewQuery }?.facts.first?.after?.contains("20") == true)

            // Without a change nothing is recorded.
            _ = await coordinator.request(.userAction, for: profile)
            #expect(try reader.changeMarks(profileID: profile).count == 2)
        } catch {
            Issue.record(error)
        }
        try? await exec(drop)
        await manager.close(session.id)
    }
}
