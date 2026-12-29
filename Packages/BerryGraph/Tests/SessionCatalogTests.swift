import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryGraph

/// The statements that one reading of a small schema sends: the tables and
/// views with their rules and the statistics.
private struct WholeReading {
    static let schema = "bd_whole_reading"
    /// In the name of every table and view here and of nothing in a catalog.
    static let mark = "zebra"

    /// All tables are alike, so more of them ask for nothing else.
    static func create(_ numbers: ClosedRange<Int>, _ driver: DriverID) -> [String] {
        let place = driver == .sqlite ? "" : "\(schema)."
        return numbers.flatMap { number in [
            """
            CREATE TABLE \(place)\(mark)_\(number) (id INTEGER NOT NULL PRIMARY KEY, name varchar(20) DEFAULT 'none' NOT NULL, total INTEGER,
                up INTEGER, CONSTRAINT \(mark)_check_\(number) CHECK (total > 0),
                CONSTRAINT \(mark)_up_\(number) FOREIGN KEY (up) REFERENCES \(place)\(mark)_\(number) (id))
            """,
            "CREATE INDEX \(mark)_name_\(number) ON \(place)\(mark)_\(number) (name)",
            "CREATE VIEW \(place)\(mark)_view_\(number) AS SELECT id, name FROM \(place)\(mark)_\(number)",
        ] }
    }

    static func drop(_ driver: DriverID) -> [String] {
        switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]
        case .sqlserver:
            (1...6).flatMap { ["DROP VIEW IF EXISTS \(schema).\(mark)_view_\($0)", "DROP TABLE IF EXISTS \(schema).\(mark)_\($0)"] }
                + ["DROP SCHEMA IF EXISTS \(schema)"]
        default: ["DROP DATABASE IF EXISTS \(schema)"]
        }
    }

    static func statements(on session: Session, schemas: [String]?) async throws -> [String] {
        let heard = Heard()
        let snapshot = try await StatementText.$listener.withValue({ heard.add($0) }) {
            let snapshot = try await SessionCatalog.reading(session) { try await SchemaSnapshotReader($0).read(schemas: schemas) }
            // Within the reading it leaves out the sequences.
            _ = await StatsHarvester.harvest(
                profileID: UUID(), connection: session.connection, driver: session.config.driver,
                scope: schemas.map(SchemaScope.schemas) ?? .allUserSchemas, now: Date()
            )
            return snapshot
        }
        #expect(snapshot.objects.allSatisfy { $0.unread == nil && $0.definition != nil && $0.rules != nil })
        return heard.statements
    }

    /// `sql` without its texts, in which a name is only compared.
    static func withoutTexts(_ sql: String) -> String {
        sql.replacingOccurrences(of: "'[^']*'", with: "''", options: .regularExpression)
    }

    /// What `sql` reads from, but for functions. The FROM in
    /// `extract(epoch FROM x)` names no table.
    static func relations(in sql: String) -> Set<String> {
        let text = withoutTexts(sql).replacingOccurrences(of: #"\bextract\(\w+ FROM\b"#, with: "", options: [.regularExpression, .caseInsensitive])
        let pattern = #"\b(?:FROM|JOIN)\s+(?:LATERAL\s+)?(?:pg_catalog\.)?((?!LATERAL\b)[A-Za-z_][\w.]*)(?![\w.]*\s*\()"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return Set(expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        })
    }

    private final class Heard: Sendable {
        private let all = Mutex<[String]>([])
        var statements: [String] { all.withLock { $0 } }
        func add(_ sql: String) { all.withLock { $0.append(sql) } }
    }
}

private func run(_ statements: [String], on connection: any DriverConnection) async throws {
    for sql in statements { for try await _ in connection.execute(sql) {} }
}

@Suite("Reading of a session's catalog")
struct SessionCatalogTests {
    /// A session on a new SQLite file, which is removed again.
    private func withFile(_ statements: [String], isReadOnly: Bool = false, _ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-session-catalog-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let writer = try await manager.open(.sqlite(path: path))
        try await run(statements, on: writer.connection)
        await manager.close(writer.id)
        var config = ConnectionConfig.sqlite(path: path)
        config.isReadOnly = isReadOnly
        let session = try await manager.open(config)
        do { try await body(session) } catch { Issue.record(error) }
        await manager.close(session.id)
    }

    @Test func theConnectionIsItsOwnAndIsClosedAfterwards() async throws {
        try await withFile(WholeReading.create(1...1, .sqlite)) { session in
            let catalog = try await SessionCatalog.reading(session) { catalog in
                #expect(await catalog.connection.ping())
                return catalog
            }
            #expect(catalog.connection.id != session.connection.id)
            #expect(catalog.engine == .sqlite && catalog.version.hasPrefix("3."))
            try await waitUntil { await !catalog.connection.ping() }
            #expect(await session.connection.ping())
        }
    }

    /// Also in a session that may write.
    @Test(arguments: [false, true])
    func nothingCanBeWritten(isReadOnly: Bool) async throws {
        try await withFile([], isReadOnly: isReadOnly) { session in
            #expect(session.config.isReadOnly == isReadOnly)
            await #expect(throws: DriverError.self) {
                try await SessionCatalog.reading(session) { try await run(["CREATE TABLE added (id INTEGER)"], on: $0.connection) }
            }
        }
    }

    /// The work here goes on after its cancellation, too.
    @Test func aReadingEndsWithItsSession() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-session-catalog-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))
        let isBegun = Gate(), isOver = Gate()
        let reading = Task {
            try await SessionCatalog.reading(session) { _ in
                await isBegun.open()
                await isOver.wait()
            }
        }
        await isBegun.wait()
        await manager.close(session.id)
        let error = await #expect(throws: DriverError.self) { try await within { try await reading.value } }
        guard case .notConnected? = error else { Issue.record("\(String(describing: error))"); return }
        // Nor does one begin after that.
        await #expect(throws: DriverError.self) { try await within { try await SessionCatalog.reading(session) { _ in } } }
        await isOver.open()
    }

    @Test func aFailureOfTheWorkIsThrownAndTheConnectionClosed() async throws {
        struct Failure: Error {}
        try await withFile([]) { session in
            let used = Mutex<(any DriverConnection)?>(nil)
            await #expect(throws: Failure.self) {
                try await SessionCatalog.reading(session) { catalog in
                    used.withLock { $0 = catalog.connection }
                    throw Failure()
                }
            }
            let kept = used.withLock { $0 }
            let connection = try #require(kept)
            try await waitUntil { await !connection.ping() }
        }
    }

    /// The work here goes on after its cancellation, like a statement that
    /// the server does not stop.
    @Test func aCancelledReadingIsNotWaitedFor() async throws {
        try await withFile([]) { session in
            let isBegun = Gate(), isOver = Gate()
            let reading = Task {
                try await SessionCatalog.reading(session) { _ in
                    await isBegun.open()
                    await isOver.wait()
                }
            }
            await isBegun.wait()
            reading.cancel()
            await #expect(throws: CancellationError.self) { try await within { try await reading.value } }
            await isOver.open()
        }
    }

    /// A second connection would read an empty database.
    @Test func aDatabaseInMemoryIsRefused() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: ":memory:"))
        await #expect(throws: DriverError.self) { try await SessionCatalog.reading(session) { _ in } }
        await manager.close(session.id)
    }

    /// SQLite is asked for each table, in the process and without a round
    /// trip. It reads the catalog alone, and asks as often for every table.
    @Test func aWholeReadingOfSQLiteReadsNoRows() async throws {
        var counts: [Int] = []
        for tables in [2, 4] {
            try await withFile(WholeReading.create(1...tables, .sqlite)) { session in
                let statements = try await WholeReading.statements(on: session, schemas: nil)
                let list = statements.joined(separator: "\n")
                // Beside the one that refuses writes, which a connection for
                // reading is opened with.
                let pragmas = statements.filter { $0.hasPrefix("PRAGMA ") && !$0.hasPrefix("PRAGMA query_only") }
                    .compactMap { $0.dropFirst(7).split(separator: "(").first.map(String.init) }
                #expect(Set(pragmas) == ["table_info", "index_list", "index_info", "foreign_key_list"], "\(list)")
                let others = statements.filter { !$0.hasPrefix("PRAGMA ") }
                #expect(others.reduce(into: Set()) { $0.formUnion(WholeReading.relations(in: $1)) } == ["sqlite_schema"], "\(list)")
                counts.append(statements.count)
            }
        }
        // A table: its columns, indexes, keys and the columns of its one
        // index. A view: its columns for the listing, then the first three.
        #expect(counts.count == 2 && counts.last.map { $0 - counts[0] } == 2 * (4 + 4), "\(counts)")
    }

    @Test func aLiveReadingOfAFileHasItsStructure() async throws {
        try await withFile(["CREATE TABLE orders (id INTEGER PRIMARY KEY)", "CREATE TABLE notes (note TEXT)"]) { session in
            let reading = try await LiveReading.read(session)
            #expect(Set(reading.snapshot.objects.map(\.key.name)) == ["orders", "notes"] && reading.statistics.rows.isEmpty)
            let report = try FindingsReport.once(reading.snapshot, reading.statistics, answers: [], dialect: nil)
            #expect(report.items.map(\.finding.table.name) == ["notes"])
        }
    }
}

private let servers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Reading of a session's catalog on servers", .serialized, .enabled(if: !servers.isEmpty))
struct SessionCatalogServerTests {
    private func withSession(on server: TestServer, _ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql, name: "whole", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        do { try await body(session) } catch { Issue.record(error) }
        await manager.close(session.id)
    }

    /// Everything that a whole reading may read from, by the names in its
    /// statements. The last ones of PostgreSQL are named by a WITH.
    private static func catalog(_ driver: DriverID) -> Set<String> {
        switch driver {
        case .postgres: [
            "pg_am", "pg_attrdef", "pg_attribute", "pg_class", "pg_collation", "pg_constraint", "pg_database", "pg_depend", "pg_description", "pg_enum",
            "pg_index", "pg_inherits", "pg_namespace", "pg_opclass", "pg_range", "pg_sequence", "pg_sequences", "pg_stat_bgwriter",
            "pg_stat_database", "pg_stat_user_indexes", "pg_stat_user_tables", "pg_tablespace", "pg_trigger", "pg_type", "asked", "base",
            "candidate", "part", "parts", "whole",
        ]
        case .sqlserver: Set([
            "allocation_units", "check_constraints", "columns", "computed_columns", "databases", "default_constraints",
            "dm_db_index_usage_stats", "dm_os_sys_info", "extended_properties", "foreign_key_columns", "foreign_keys", "identity_columns",
            "index_columns", "indexes", "internal_partitions", "key_constraints", "objects", "parameters", "partition_schemes",
            "partitions", "schemas", "sql_modules", "tables", "triggers", "types", "views",
        ].map { "sys.\($0)" })
        // MariaDB from 13 on is asked whether the account may read
        // `mysql.db`, which holds rights, without a row.
        default: Set([
            "CHECK_CONSTRAINTS", "COLUMNS", "KEY_COLUMN_USAGE", "PARTITIONS", "REFERENTIAL_CONSTRAINTS", "SCHEMA_PRIVILEGES", "STATISTICS",
            "TABLES", "TABLE_CONSTRAINTS", "USER_PRIVILEGES", "VIEWS",
        ].map { "information_schema.\($0)" }).union(["mysql.db"]).union([
            "setup_actors", "setup_consumers", "setup_instruments", "setup_objects", "table_io_waits_summary_by_index_usage",
        ].map { "performance_schema.\($0)" })
        }
    }

    /// No statement for each table and none that reads one: only a text in it
    /// names a table.
    @Test(arguments: servers)
    func aWholeReadingAsksOnceForAllTablesAndReadsNoRows(server: TestServer) async throws {
        try await withSession(on: server) { session in
            let driver = session.config.driver
            var readings: [[String]] = []
            do {
                try await run(
                    WholeReading.drop(driver) + ["CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(WholeReading.schema)"]
                        + WholeReading.create(1...2, driver), on: session.connection
                )
                // The first reading of a session also asks what the server is.
                _ = try await WholeReading.statements(on: session, schemas: [WholeReading.schema])
                readings.append(try await WholeReading.statements(on: session, schemas: [WholeReading.schema]))
                try await run(WholeReading.create(3...6, driver), on: session.connection)
                readings.append(try await WholeReading.statements(on: session, schemas: [WholeReading.schema]))
            } catch {
                Issue.record(error)
            }
            try? await run(WholeReading.drop(driver), on: session.connection)

            let few = try #require(readings.first), many = try #require(readings.last)
            let list = many.joined(separator: "\n---\n")
            #expect(few.count > 5 && few.map(WholeReading.relations(in:)) == many.map(WholeReading.relations(in:)), "\(few.count) and \(many.count):\n\(few.joined(separator: "\n---\n"))\n=====\n\(list)")
            #expect(many.allSatisfy { !WholeReading.withoutTexts($0).localizedCaseInsensitiveContains(WholeReading.mark) }, "\(list)")
            let read = many.reduce(into: Set<String>()) { $0.formUnion(WholeReading.relations(in: $1)) }
            #expect(read.subtracting(Self.catalog(driver)) == [], "\(list)")
        }
    }

    /// Where the server can refuse a write, it does, also in a session that
    /// may write.
    @Test(arguments: TestServer.postgresFamily + TestServer.mysqlFamily)
    func theServerRefusesAWrite(server: TestServer) async throws {
        try await withSession(on: server) { session in
            #expect(!session.config.isReadOnly)
            let name = "bd_read_only_\(UUID().uuidString.prefix(8).lowercased())"
            await #expect(throws: DriverError.self) {
                try await SessionCatalog.reading(session) { try await run(["CREATE TABLE \(name) (id INTEGER)"], on: $0.connection) }
            }
            // It would fail if the table were there.
            try await run(["CREATE TABLE \(name) (id INTEGER)", "DROP TABLE \(name)"], on: session.connection)
        }
    }

    /// The work has the time limit of catalog reads. A read in it that is
    /// refused leaves the rest usable, and the search path that the rules
    /// are read under does not stay for what comes after.
    @Test(arguments: TestServer.postgresFamily)
    func theWorkRunsInOneBoundedScope(server: TestServer) async throws {
        try await withSession(on: server) { session in
            let settings = try await SessionCatalog.reading(session) { catalog in
                func setting(_ name: String) async throws -> String? {
                    var value: String?
                    for try await event in catalog.connection.execute("SELECT current_setting('\(name)')") {
                        if case .rows(let rows) = event { value = rows.first?.first?.displayString ?? value }
                    }
                    return value
                }
                let path = try await setting("search_path")
                await #expect(throws: DriverError.self) {
                    try await withCatalogReads(on: catalog.introspector) { try await run(["SELECT 1 / 0"], on: catalog.connection) }
                }
                try await withCatalogReads(on: catalog.introspector) {
                    try await run(["SET LOCAL search_path = ''"], on: catalog.connection)
                }
                let after = try await setting("search_path")
                return [try await setting("statement_timeout"), after == path ? "same" : after]
            }
            #expect(settings == ["15s", "same"])
        }
    }

    /// The last value of a sequence is asked for, and the finding has it.
    @Test(arguments: TestServer.postgresFamily)
    func aLiveReadingSeesAKeyNearItsLimit(server: TestServer) async throws {
        try await withSession(on: server) { session in
            let schema = "bd_live_\(UUID().uuidString.prefix(8).lowercased())"
            try await run([
                "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id serial PRIMARY KEY)",
                "SELECT setval('\(schema).orders_id_seq', 2000000000)",
            ], on: session.connection)
            do {
                let reading = try await LiveReading.read(session, schemas: [schema])
                #expect(reading.snapshot.objects.map(\.key.name) == ["orders"])
                #expect(reading.statistics.gaps.filter { $0.reason == .onlyWhenAsked }.isEmpty)
                let report = try FindingsReport.once(reading.snapshot, reading.statistics, answers: [], dialect: nil)
                let near = report.items.map(\.finding).filter { $0.check == .keyNearLimit }
                #expect(near.map(\.table.name) == ["orders"] && near.map(\.place.column) == ["id"])
            } catch {
                Issue.record(error)
            }
            try await run(["DROP SCHEMA \(schema) CASCADE"], on: session.connection)
        }
    }

    /// The read of a last value locks the sequence until its transaction ends,
    /// so without a scope around the work each part ends its own.
    @Test(arguments: TestServer.postgresFamily)
    func sequencesAreReadWithoutAScopeAroundTheWork(server: TestServer) async throws {
        try await withSession(on: server) { session in
            let schema = "bd_sequences_\(UUID().uuidString.prefix(8).lowercased())"
            try await run([
                "CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).orders (id serial PRIMARY KEY)",
                "INSERT INTO \(schema).orders DEFAULT VALUES",
            ], on: session.connection)
            do {
                for inOneScope in [true, false] {
                    let (reading, locks) = try await SessionCatalog.reading(
                        session, inOneScope: inOneScope
                    ) { catalog async throws -> (StatsReading, String?) in
                        let reading = await StatsHarvester.harvest(
                            profileID: UUID(), connection: catalog.connection, driver: .postgres, scope: .schemas([schema]), now: Date()
                        )
                        var locks: String?
                        let sql = """
                            SELECT count(*) FROM pg_locks l JOIN pg_class c ON c.oid = l.relation
                            WHERE l.pid = pg_backend_pid() AND c.relname = 'orders_id_seq'
                            """
                        for try await event in catalog.connection.execute(sql) {
                            if case .rows(let rows) = event { locks = rows.first?.first?.displayString ?? locks }
                        }
                        return (reading, locks)
                    }
                    #expect(locks == "0")
                    #expect(reading.gaps.contains { $0.reason == .onlyWhenAsked } == inOneScope)
                    #expect((reading.rows.first?.health?.keys?.first?.last == 1) != inOneScope)
                }
            } catch {
                Issue.record(error)
            }
            try await run(["DROP SCHEMA \(schema) CASCADE"], on: session.connection)
        }
    }
}
