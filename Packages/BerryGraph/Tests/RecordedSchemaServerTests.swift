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

    /// What reading a server again gives is the baseline to the letter, until
    /// something changes there.
    @Test("A baseline: no difference until an index is added, and none once it is gone", arguments: pastServers)
    func anIndexIsAddedAndReverted(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let config = ConnectionConfig(
            driver: driver, name: "baseline", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let harvested = try await manager.open(config)
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(driverID: driver.rawValue, name: "baseline")
        try store.save(profile)
        try store.saveSchemaScope(profileID: profile.id, selectedSchemas: [Self.schema], now: Date())
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in harvested.connection.introspector })
        let baselines = SchemaBaselines(store: store)

        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }
        func check() async throws -> SchemaBaseline.Check? {
            _ = await coordinator.request(.userAction, for: profile.id)
            await coordinator.waitUntilIdle(profileID: profile.id)
            return try baselines.baseline(of: profile.id)?.check
        }

        do {
            try await exec(cleanUp(driver) + create(driver))
            _ = try await check()
            try baselines.pin(baselines.recordedWhole(profile.id), from: .now, for: profile.id, at: Date())
            let clean = try await check()
            #expect(clean?.counted == 0 && clean?.problem == nil, "\(String(describing: clean))")
            try await exec(["CREATE INDEX buyer_added ON \(Self.schema).buyer (code, id)"])
            let drifted = try await check()
            #expect(drifted?.counted == 1 && drifted?.problem == nil, "\(String(describing: drifted))")
            let drop = driver == .postgres ? "DROP INDEX \(Self.schema).buyer_added" : "DROP INDEX buyer_added ON \(Self.schema).buyer"
            try await exec([drop])
            let reverted = try await check()
            #expect(reverted?.counted == 0 && reverted?.problem == nil, "\(String(describing: reverted))")
            #expect(try baselines.drifts(of: profile.id).map(\.reason) == [.matched])
        } catch {
            Issue.record(error)
        }
        try? await exec(cleanUp(driver))
        await manager.close(session.id)
        await manager.close(harvested.id)
    }

    @Test("Cases 1, 7, 10 and 11: a recorded state and a file against the server they came from", arguments: pastServers)
    func thePastAndAFileAgainstTheirServer(server: TestServer) async throws {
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
        // A pass goes on reading after its outcome is there.
        let harvested = try await manager.open(config)
        let store = try BerryStore(path: ":memory:")
        let profile = UUID()
        try store.saveSchemaScope(profileID: profile, selectedSchemas: [Self.schema], now: Date())
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in harvested.connection.introspector })

        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in session.connection.execute(sql) {} }
        }
        /// The time under which the pass is recorded.
        func record() async throws -> Date {
            _ = await coordinator.request(.userAction, for: profile)
            try await waitUntil {
                guard let state = try? store.schemaGraphState(profileID: profile), let checked = state.lastCheckedAt else { return false }
                return state.rulesCheckedAt == checked && (try? store.hasCatalogFacts(profileID: profile)) == true
            }
            return try #require(try store.schemaGraphState(profileID: profile)?.lastCheckedAt)
        }
        func reader(readsListed: Bool) async throws -> SchemaSnapshotReader {
            let introspector = try #require(session.connection.introspector as? any TableRulesReading)
            let facts = try await #require(introspector as? any CatalogFactsReading).catalogFacts(scope: .schemas([Self.schema]))
            let version = try #require(facts.version)
            let engine = try #require(SchemaSnapshot.Engine(driver: driver, version: version))
            return SchemaSnapshotReader(introspector: introspector, engine: engine, version: version, readsListed: readsListed)
        }
        func now() async throws -> SchemaSnapshot { try await reader(readsListed: true).read(schemas: [Self.schema]) }
        /// The script that brings nothing but removals, and whether the
        /// server, which nobody changed, is taken for what was compared.
        func script(from source: SchemaSnapshot) async throws -> (script: SchemaScript?, isCurrent: Bool) {
            let target = try await now()
            let builder = SchemaScriptBuilder(
                comparison: try SchemaComparison(source: source, target: target), source: source, target: target, driver: driver,
                dialect: session.dialect
            )
            let all = Set(builder.items.map(\.id))
            // As before a script is written, which needs no form of the history.
            let found = try await reader(readsListed: false).read(named: builder.watched(by: all))
            #expect(!all.isEmpty && !found.isEmpty)
            return (builder.script(for: all, read: [:]), builder.isCurrent(found, for: all))
        }
        func past(_ date: Date) throws -> SchemaSnapshot {
            try RecordedSchemaReader(store: store).read(profileID: profile, driver: driver, at: date, schemas: [Self.schema])
        }

        do {
            try await exec(cleanUp(driver) + create(driver))
            let first = try await record()
            let live = try await now()
            let same = try SchemaComparison(source: past(first), target: live)
            let found = same.entries.filter { $0.outcome == .different || $0.source == nil || $0.target == nil }
            #expect(found.isEmpty, "\(found.map { "\($0.id.name): \(String(describing: $0.definition)) \($0.rules)" })")
            #expect(same.entries.count == (isSQLServer ? 4 : 3) && same.doubts.isEmpty, "\(same.doubts)")
            let unrecorded = Set(same.entries.flatMap(\.unrecorded).compactMap(\.fact))
            #expect(unrecorded.isEmpty, "\(unrecorded)")

            let data = try SchemaFile.data(of: live)
            #expect(try SchemaComparison(source: SchemaFile.snapshot(from: data), target: live).isClean)
            let again = try await SchemaFile.data(of: now())
            func lines(_ data: Data) -> [Substring] {
                String(decoding: data, as: UTF8.self).split(separator: "\n").filter { !$0.contains("\"written_at\"") }
            }
            #expect(lines(again) == lines(data))

            try await exec(["ALTER TABLE \(Self.schema).buyer ADD passing int NULL", "ALTER TABLE \(Self.schema).buyer ADD note varchar(30)"])
            _ = try await record()
            try await exec(["ALTER TABLE \(Self.schema).buyer DROP COLUMN passing"])
            let last = try await record()
            if isSQLServer {
                try await exec(["ALTER TABLE \(Self.schema).buyer ALTER COLUMN note varchar(60) NULL"])
                let widened = try await record()
                let result = try SchemaComparison(source: past(last), target: past(widened))
                let columns = result.entries.flatMap { $0.definition?.columnsChanged ?? [] }
                #expect(columns.map(\.from.type) == ["varchar(30)"] && columns.map(\.to.type) == ["varchar(60)"])
                #expect(result.differences == 1 && result.unrecordedCount == 0)
                #expect(try store.schemaChangeMarks(profileID: profile).first?.rulesChanged == 1)
            }
            for target in [try await now(), try past(last)] {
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
        } catch {
            Issue.record(error)
        }
        try? await exec(cleanUp(driver))
        await manager.close(session.id)
        await manager.close(harvested.id)
    }
}
