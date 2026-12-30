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

private let pastServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Comparison with the past on servers", .serialized, .enabled(if: !pastServers.isEmpty))
struct RecordedSchemaServerTests {
    private static let schema = "bd_compare_past"

    private func cleanUp(_ driver: DriverID) -> [String] {
        let schema = Self.schema
        return switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]
        case .sqlserver: [
            // The table for its history has a name that only the server knows.
            """
            DECLARE @history nvarchar(300) = (SELECT QUOTENAME(OBJECT_SCHEMA_NAME(history_table_id)) + '.' + QUOTENAME(OBJECT_NAME(history_table_id))
                FROM sys.tables WHERE object_id = OBJECT_ID('\(schema).price') AND history_table_id IS NOT NULL);
            IF @history IS NOT NULL
            BEGIN
                EXEC('ALTER TABLE \(schema).price SET (SYSTEM_VERSIONING = OFF)');
                EXEC('DROP TABLE ' + @history);
            END
            """,
            "DROP TABLE IF EXISTS \(schema).price",
            "DROP VIEW IF EXISTS \(schema).big", "DROP TABLE IF EXISTS \(schema).orders", "DROP TABLE IF EXISTS \(schema).buyer",
            "DROP SCHEMA IF EXISTS \(schema)",
        ]
        default: ["DROP DATABASE IF EXISTS \(schema)"]
        }
    }

    /// What the history and a comparison read differently: lengths, quoted
    /// defaults, sequences and names that the server chooses.
    private func create(_ driver: DriverID) -> [String] {
        let schema = Self.schema
        let id = switch driver {
        case .postgres: "id serial PRIMARY KEY"
        case .sqlserver: "id int IDENTITY(1,1) PRIMARY KEY"
        default: "id int AUTO_INCREMENT PRIMARY KEY"
        }
        let double = driver == .sqlserver ? "twice AS (total * 2) PERSISTED" : "twice int GENERATED ALWAYS AS (total * 2) STORED"
        // Declared without a name for the table of its history.
        let temporal = """
            CREATE TABLE \(schema).price (id int PRIMARY KEY, amount int, since datetime2 GENERATED ALWAYS AS ROW START NOT NULL,
                until datetime2 GENERATED ALWAYS AS ROW END NOT NULL, PERIOD FOR SYSTEM_TIME (since, until)) WITH (SYSTEM_VERSIONING = ON)
            """
        return [
            "CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(schema)",
            "CREATE TABLE \(schema).buyer (\(id), code varchar(20) NOT NULL DEFAULT 'none' UNIQUE)",
            """
            CREATE TABLE \(schema).orders (\(id), buyer int, total int DEFAULT 1, \(double), CHECK (total > 0),
                FOREIGN KEY (buyer) REFERENCES \(schema).buyer (id) ON DELETE CASCADE)
            """,
            "CREATE INDEX orders_total ON \(schema).orders (total)",
            "CREATE VIEW \(schema).big AS SELECT o.id FROM \(schema).orders o WHERE o.total > 10",
        ] + (driver == .sqlserver ? [temporal] : [])
    }

    /// A server that has the schema of these tests, and a store that records it.
    private struct Place {
        let driver: DriverID
        let session: Session
        let store: BerryStore
        let profile: UUID
        let coordinator: HarvestCoordinator

        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }

        /// The time under which the pass is recorded.
        func record() async throws -> Date {
            _ = await coordinator.request(.userAction, for: profile)
            // A pass goes on reading after its outcome is there.
            await coordinator.waitUntilIdle(profileID: profile)
            let state = try #require(try store.schemaGraphState(profileID: profile))
            let checked = try #require(state.lastCheckedAt)
            let hasFacts = try store.hasCatalogFacts(profileID: profile)
            #expect(state.rulesCheckedAt == checked && hasFacts, "\(state)")
            return checked
        }

        func reader(readsListed: Bool) async throws -> SchemaSnapshotReader {
            let introspector = try #require(session.connection.introspector as? any TableRulesReading)
            let facts = try await #require(introspector as? any CatalogFactsReading).catalogFacts(scope: .schemas([RecordedSchemaServerTests.schema]))
            let version = try #require(facts.version)
            let engine = try #require(SchemaSnapshot.Engine(driver: driver, version: version))
            return SchemaSnapshotReader(introspector: introspector, engine: engine, version: version, readsListed: readsListed)
        }

        func now() async throws -> SchemaSnapshot { try await reader(readsListed: true).read(schemas: [RecordedSchemaServerTests.schema]) }
    }

    private func withShop(on server: TestServer, _ body: (Place) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let config = ConnectionConfig(
            driver: driver, name: "past", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let harvested = try await manager.open(config)
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(driverID: driver.rawValue, name: "past")
        try store.save(profile)
        try store.saveSchemaScope(profileID: profile.id, selectedSchemas: [Self.schema], now: Date())
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in harvested.connection.introspector })
        let place = Place(driver: driver, session: session, store: store, profile: profile.id, coordinator: coordinator)
        do {
            try await place.exec(cleanUp(driver) + create(driver))
            try await body(place)
        } catch {
            Issue.record(error)
        }
        try? await place.exec(cleanUp(driver))
        await manager.close(session.id)
        await manager.close(harvested.id)
    }

    @Test(arguments: pastServers)
    func tableCommentIsReadOnEveryServer(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let hasViewComments = place.driver != .mysql
            try await place.exec([SchemaScriptRun.comment(on: "TABLE", "orders", in: Self.schema, "Orders of the shop", place.driver)])
            if hasViewComments {
                try await place.exec([SchemaScriptRun.comment(on: "VIEW", "big", in: Self.schema, "Large orders", place.driver)])
            }
            let objects = try await place.now().objects
            func rules(of name: String) -> TableRules? { objects.first { $0.key.name == name }?.rules }
            let orders = try #require(rules(of: "orders")), buyer = try #require(rules(of: "buyer"))
            #expect(orders.comment == "Orders of the shop" && orders.unknown == nil)
            #expect(buyer.comment == "" && buyer.unknown == nil)
            if hasViewComments { #expect(rules(of: "big")?.comment == "Large orders") }
        }
    }

    /// The server has the word VIEW in the place of the comment.
    @Test(arguments: TestServer.mysqlFamily)
    func viewOfMySQLHasNoComment(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let objects = try await place.now().objects
            let view = try #require(objects.first { $0.key.name == "big" })
            #expect(view.rules?.comment == "" && view.rules?.viewText != nil)
        }
    }

    /// Named from the history, as the version of a recorded change, and as it
    /// is read where nothing is recorded.
    @Test("A named point: no difference to the schema that was named", arguments: pastServers)
    func aNamedSchemaEqualsThePresentOne(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let points = SchemaPoints(store: place.store)
            _ = try await place.record()
            let change = try #require(try place.store.schemaChangeMarks(profileID: place.profile).first)
            let named = [
                "recorded": try SchemaBaselines(store: place.store).recordedWhole(place.profile),
                "change": try points.recorded(place.profile, at: change.at),
                "read": try await place.now(),
            ]
            for (name, snapshot) in named { try points.add(snapshot, for: place.profile, name: name, note: "") }
            let present = try await place.now()
            for point in try points.all(of: place.profile) {
                #expect(point.coverage?.objects == present.objects.count && point.coverage?.unread == 0, "\(point)")
                #expect(point.coverage?.schemas == [Self.schema], "\(point)")
                let result = try SchemaComparison(source: points.schema(of: point.id), target: present)
                let found = result.entries.filter { $0.outcome != .equal }
                #expect(found.isEmpty, "\(point.name): \(found)")
                #expect(result.isClean, "\(point.name): \(result.doubts) \(result.uncovered)")
            }
        }
    }

    /// What reading a server again gives is the baseline to the letter, until
    /// something changes there.
    @Test("A baseline: no difference until an index is added, and none once it is gone", arguments: pastServers)
    func anIndexIsAddedAndReverted(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let baselines = SchemaBaselines(store: place.store)
            func check() async throws -> SchemaBaseline.Check? {
                _ = try await place.record()
                return try baselines.baseline(of: place.profile)?.check
            }
            _ = try await check()
            try baselines.pin(baselines.recordedWhole(place.profile), from: .now, for: place.profile, at: Date())
            let clean = try await check()
            #expect(clean?.counted == 0 && clean?.problem == nil, "\(String(describing: clean))")
            try await place.exec(["CREATE INDEX buyer_added ON \(Self.schema).buyer (code, id)"])
            let drifted = try await check()
            #expect(drifted?.counted == 1 && drifted?.problem == nil, "\(String(describing: drifted))")
            let isPostgres = place.driver == .postgres
            try await place.exec([isPostgres ? "DROP INDEX \(Self.schema).buyer_added" : "DROP INDEX buyer_added ON \(Self.schema).buyer"])
            let reverted = try await check()
            #expect(reverted?.counted == 0 && reverted?.problem == nil, "\(String(describing: reverted))")
            #expect(try baselines.drifts(of: place.profile).map(\.reason) == [.matched])
        }
    }

    @Test("Cases 1, 7, 10 and 11: a recorded state and a file against the server they came from", arguments: pastServers)
    func thePastAndAFileAgainstTheirServer(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let (driver, store, profile) = (place.driver, place.store, place.profile)
            /// The script that brings nothing but removals, and whether the
            /// server, which nobody changed, is taken for what was compared.
            func script(from source: SchemaSnapshot) async throws -> (script: SchemaScript?, isCurrent: Bool) {
                let target = try await place.now()
                let builder = SchemaScriptBuilder(
                    comparison: try SchemaComparison(source: source, target: target), source: source, target: target, driver: driver,
                    dialect: place.session.dialect
                )
                let all = Set(builder.items.map(\.id))
                // As before a script is written, which needs no form of the history.
                let found = try await place.reader(readsListed: false).read(named: builder.watched(by: all))
                #expect(!all.isEmpty && !found.isEmpty)
                return (builder.script(for: all, read: [:]), builder.isCurrent(found, for: all))
            }
            func past(_ date: Date) throws -> SchemaSnapshot {
                try RecordedSchemaReader(store: store).read(profileID: profile, driver: driver, at: date, schemas: [Self.schema])
            }

            let first = try await place.record()
            let live = try await place.now()
            let same = try SchemaComparison(source: past(first), target: live)
            let found = same.entries.filter { $0.outcome == .different || $0.source == nil || $0.target == nil }
            #expect(found.isEmpty, "\(found.map { "\($0.id.name): \(String(describing: $0.definition)) \($0.rules)" })")
            #expect(same.entries.count == (driver == .sqlserver ? 4 : 3) && same.doubts.isEmpty, "\(same.doubts)")
            let unrecorded = Set(same.entries.flatMap(\.unrecorded).compactMap(\.fact))
            #expect(unrecorded.isEmpty, "\(unrecorded)")

            let data = try SchemaFile.data(of: live)
            #expect(try SchemaComparison(source: SchemaFile.snapshot(from: data), target: live).isClean)
            let again = try await SchemaFile.data(of: place.now())
            func lines(_ data: Data) -> [Substring] {
                String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.contains("\"written_at\"") }
            }
            #expect(lines(again) == lines(data))

            try await place.exec(["ALTER TABLE \(Self.schema).buyer ADD passing int NULL", "ALTER TABLE \(Self.schema).buyer ADD note varchar(30)"])
            _ = try await place.record()
            try await place.exec(["ALTER TABLE \(Self.schema).buyer DROP COLUMN passing"])
            let last = try await place.record()
            if driver == .sqlserver {
                try await place.exec(["ALTER TABLE \(Self.schema).buyer ALTER COLUMN note varchar(60) NULL"])
                let widened = try await place.record()
                let result = try SchemaComparison(source: past(last), target: past(widened))
                let columns = result.entries.flatMap { $0.definition?.columnsChanged ?? [] }
                #expect(columns.map(\.from.type) == ["varchar(30)"] && columns.map(\.to.type) == ["varchar(60)"])
                #expect(result.differences == 1 && result.unrecordedCount == 0)
                #expect(try store.schemaChangeMarks(profileID: profile).first?.rulesChanged == 1)
            }
            for target in [try await place.now(), try past(last)] {
                let result = try SchemaComparison(source: past(first), target: target)
                let changed = result.entries.filter { $0.outcome == .different }
                #expect(changed.map(\.id.name) == ["buyer"], "\(changed)")
                #expect(changed.first?.definition?.columnsAdded == ["note"] && changed.first?.definition?.columnsRemoved == [])
                #expect(changed.first?.rules.isEmpty == true, "\(changed.first?.rules ?? [])")
            }
            let recorded = try past(first)
            let changes = try await script(from: recorded)
            #expect(changes.isCurrent)
            // Without anything in it every table and view is looked at again.
            var empty = SchemaSnapshot(
                engine: recorded.engine, version: recorded.version, readAt: recorded.readAt, schemas: recorded.schemas, objects: [],
                facts: recorded.facts
            )
            (empty.origin, empty.limitedTo) = (.history, recorded.limitedTo)
            let removal = try await script(from: empty)
            #expect(removal.isCurrent)
            // The history of SQL Server has no length.
            let back = removal.script?.wayBack.map(\.sql) ?? []
            #expect(back.contains { $0.contains("(20)") }, "\(back)")
        }
    }

    /// The numbers of a table are kept with the mark of its columns as they
    /// are read for its page, and compared with the stored schema later.
    @Test(arguments: pastServers)
    func aStoredSchemaGivesTheSameMark(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let table = "\(Self.schema).buyer"
            // Types whose text has a length, a scale, a schema or a list.
            let added: [String] = switch place.driver {
            case .postgres: [
                "CREATE TYPE \(Self.schema).mood AS ENUM ('sad', 'ok')",
                "ALTER TABLE \(table) ADD price numeric(9,2), ADD seen timestamp(3) with time zone, ADD mood \(Self.schema).mood, ADD tags text[]",
            ]
            case .sqlserver: ["ALTER TABLE \(table) ADD price decimal(9,2), seen datetime2(3), note nvarchar(max), born date, mail sysname NULL"]
            default: [
                "ALTER TABLE \(table) ADD price decimal(9,2) unsigned, ADD seen datetime(3), ADD mood enum('sad', 'it''s ok'), ADD big bigint unsigned",
            ]
            }
            try await place.exec(added)
            _ = try await place.record()
            let stored = try RecordedSchemaReader(store: place.store).latest(profileID: place.profile, driver: place.driver)
            let read = try await place.now()
            #expect(stored.objects.count >= 3 && stored.objects.count == read.objects.count)
            for object in stored.objects + read.objects {
                let table = TableRef(database: object.key.database, name: object.key.name)
                let columns = try await place.session.connection.introspector.tableDetail(table).columns
                let mark = Measurements.mark(of: object)
                #expect(
                    mark == Measurements.mark(of: columns),
                    "\(table.name): \(object.definition?.columns.map(\.type) ?? []), \(columns.map { $0.exactType ?? $0.declaredType })"
                )
            }
        }
    }

    /// A name is confirmed against what is read of one table, and compared
    /// with the stored schema later.
    @Test(arguments: pastServers)
    func factsForANameAreTheSameFromServerAndHistory(server: TestServer) async throws {
        try await withShop(on: server) { place in
            let date = try await place.record()
            let stored = try RecordedSchemaReader(store: place.store).read(
                profileID: place.profile, driver: place.driver, at: date, schemas: [Self.schema]
            )
            let connection = place.session.connection
            // The scope of a pass empties the search path. Here it finds the
            // tables of the view, which a reading outside of it would show.
            if place.driver == .postgres { try await place.exec(["SET search_path TO \(Self.schema)"]) }
            _ = await (connection as? any StatementBoundingConnection)?.boundEachStatement(by: .seconds(30))
            let introspector = try #require(connection.introspector as? any TableRulesReading)
            func scoped<T: Sendable>(_ body: () async throws -> T) async throws -> T {
                guard let scoping = introspector as? any CatalogReadScoping else { return try await body() }
                return try await scoping.withCatalogReads(body)
            }
            let engine = stored.engine
            for name in ["orders", "buyer", "big"] {
                let object = try #require(stored.objects.first { $0.key.name == name })
                let ref = TableRef(database: Self.schema, name: name)
                let rules = try await scoped { try await introspector.tableRules([ref]) }[ref]
                let detail = try #require(try await scoped { try await introspector.tableDetails([ref]) }.first)
                for column in [nil] + detail.columns.map({ Optional($0.name) }) {
                    let now = AnnotationFacts(detail, rules, column: column, on: engine)
                    let then = AnnotationFacts(object, column: column, on: engine)
                    #expect(now.changed(since: then, engine: engine) == [], "\(name).\(column ?? ""): \(now) \(then)")
                    #expect(column == nil || now.type != nil, "\(name).\(column ?? "")")
                    if name == "big", column == nil { #expect(now.query != nil && then.query != nil, "\(engine)") }
                }
            }
        }
    }
}
