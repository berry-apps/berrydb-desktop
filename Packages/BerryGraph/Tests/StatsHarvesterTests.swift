import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

private func text(_ values: String...) -> [BerryValue] { values.map { .text($0) } }

private let postgresTableColumns = ["schemaname", "relname", "n_rows", "seq_scan", "idx_scan", "size_bytes"]

private let postgresTables = RecordedConnection.Reply.rows(
    "pg_stat_user_tables",
    columns: postgresTableColumns,
    rows: [
        [.text("shop"), .text("orders"), .int(100), .int(7), .int(40), .int(16_384)],
        [.text("archive"), .text("orders"), .int(5), .int(1), .int(0), .int(8_192)],
    ]
)

private let postgresIndexes = RecordedConnection.Reply.rows(
    "pg_stat_user_indexes",
    columns: ["schemaname", "relname", "indexrelname", "idx_scan"],
    rows: [
        [.text("shop"), .text("orders"), .text("orders_pkey"), .int(40)],
        [.text("archive"), .text("orders"), .text("orders_pkey"), .int(0)],
    ]
)

/// A connection that answers both Postgres statistics views, each statement
/// by the view it reads.
private func postgresStatistics(
    scopesReads: Bool = false, hold: (@Sendable (String) async -> Void)? = nil
) -> RecordedConnection {
    RecordedConnection(
        matching: .contains, replies: [postgresTables, postgresIndexes], scopesReads: scopesReads, hold: hold
    )
}

@Suite("Statistics mapping")
struct StatsHarvesterTests {
    let profile = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ records: [SchemaStatsRecord], _ database: String, _ name: String) -> SchemaStatsRecord? {
        records.first { $0.database == database && $0.name == name }
    }

    /// The same table name in two schemas is two tables; a merge by bare name
    /// would give both the numbers of whichever row came first.
    @Test func twoTablesOfOneNameInTwoSchemasKeepTheirOwnNumbers() {
        let records = StatsHarvester.postgresRows(
            tables: [
                ["schemaname": "shop", "relname": "orders", "n_rows": "100", "seq_scan": "7", "idx_scan": "40", "size_bytes": "16384"],
                ["schemaname": "archive", "relname": "orders", "n_rows": "5", "seq_scan": "1", "idx_scan": "0", "size_bytes": "8192"],
            ],
            indexes: [], profileID: profile, now: now
        )
        #expect(records.count == 2)
        let shop = record(records, "shop", "orders")
        let archive = record(records, "archive", "orders")
        #expect(shop?.rows == 100 && shop?.seqScan == 7 && shop?.idxScan == 40 && shop?.sizeBytes == 16_384)
        #expect(archive?.rows == 5 && archive?.seqScan == 1 && archive?.idxScan == 0 && archive?.sizeBytes == 8_192)
        #expect(records.allSatisfy { $0.profileID == profile && $0.updatedAt == now })
    }

    @Test func indexRowsFoldIntoTheirOwnTableOnly() {
        let records = StatsHarvester.postgresRows(
            tables: [
                ["schemaname": "shop", "relname": "orders", "n_rows": "1"],
                ["schemaname": "archive", "relname": "orders", "n_rows": "1"],
                ["schemaname": "shop", "relname": "customers", "n_rows": "1"],
            ],
            indexes: [
                ["schemaname": "shop", "relname": "orders", "indexrelname": "orders_pkey", "idx_scan": "5"],
                ["schemaname": "shop", "relname": "orders", "indexrelname": "orders_customer_idx", "idx_scan": "0"],
                ["schemaname": "archive", "relname": "orders", "indexrelname": "orders_pkey", "idx_scan": "9"],
                ["schemaname": "elsewhere", "relname": "orders", "indexrelname": "stray_idx", "idx_scan": "1"],
            ],
            profileID: profile, now: now
        )
        // Keys are sorted so the stored text does not change between passes
        // that report the same numbers.
        #expect(record(records, "shop", "orders")?.indexStats
            == #"{"orders_customer_idx":{"idxScan":0},"orders_pkey":{"idxScan":5}}"#)
        #expect(record(records, "archive", "orders")?.indexStats == #"{"orders_pkey":{"idxScan":9}}"#)
        #expect(record(records, "shop", "customers")?.indexStats == nil)
        #expect(records.count == 3)
    }

    @Test func aRowWithoutAnIdentityIsSkippedAndAnUnreadNumberStaysEmpty() {
        let records = StatsHarvester.postgresRows(
            tables: [
                ["relname": "no_schema", "n_rows": "1"],
                ["schemaname": "shop", "n_rows": "1"],
                ["schemaname": "shop", "relname": "orders", "n_rows": "many", "size_bytes": "4096"],
            ],
            indexes: [], profileID: profile, now: now
        )
        #expect(records.count == 1)
        #expect(records.first?.rows == nil && records.first?.sizeBytes == 4_096)
        #expect(records.first?.seqScan == nil && records.first?.idxScan == nil)
    }

    @Test func mysqlRowsAreKeyedBySchemaAndCarryOnlyRowsAndSize() {
        let records = StatsHarvester.mysqlRows(
            tables: [
                ["table_schema": "shop", "table_name": "orders", "n_rows": "100", "size_bytes": "49152"],
                ["table_schema": "archive", "table_name": "orders", "n_rows": "5", "size_bytes": "16384"],
                ["table_name": "orphan", "n_rows": "1"],
            ],
            profileID: profile, now: now
        )
        #expect(records.count == 2)
        let shop = record(records, "shop", "orders")
        let archive = record(records, "archive", "orders")
        #expect(shop?.rows == 100 && shop?.sizeBytes == 49_152)
        #expect(archive?.rows == 5 && archive?.sizeBytes == 16_384)
        #expect(records.allSatisfy { $0.seqScan == nil && $0.idxScan == nil && $0.indexStats == nil && $0.updatedAt == now })
    }

    @Test func postgresScopeFiltersOnTheSchemaName() {
        #expect(StatsHarvester.postgresScope(.allUserSchemas) == """
            schemaname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') \
            AND schemaname NOT LIKE 'pg!_temp!_%' ESCAPE '!' \
            AND schemaname NOT LIKE 'pg!_toast!_temp!_%' ESCAPE '!'
            """)
        #expect(StatsHarvester.postgresScope(.schemas(["shop", "a'b"])) == "schemaname IN ('shop', 'a''b')")
        #expect(StatsHarvester.postgresScope(.schemas(["back\\slash"])) == #"schemaname IN (E'back\\slash')"#)
        #expect(StatsHarvester.postgresScope(.schemas([])) == "FALSE")
    }

    /// A quote followed by a combining mark is one `Character`, which does
    /// not equal the quote; the quote is still doubled. Compared as UTF-8
    /// bytes, since `String` equality treats canonically equivalent
    /// spellings as equal.
    @Test func postgresScopeDoublesAQuoteBeforeACombiningMark() {
        let scope = StatsHarvester.postgresScope(.schemas(["a'\u{0301}b"]))
        #expect(Array(scope.utf8) == Array("schemaname IN ('a''\u{0301}b')".utf8))
        let leading = StatsHarvester.postgresScope(.schemas(["\u{0301}a"]))
        #expect(Array(leading.utf8) == Array("schemaname IN ('\u{0301}a')".utf8))
    }

    /// A name with a backslash is written as a hexadecimal utf8mb4 literal,
    /// which MySQL reads the same with or without `NO_BACKSLASH_ESCAPES`.
    @Test func mysqlScopeFiltersOnTheSchemaNameUnderEverySQLMode() {
        #expect(StatsHarvester.mysqlScope(.allUserSchemas, currentDatabase: nil)
            == "TABLE_SCHEMA NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')")
        #expect(StatsHarvester.mysqlScope(.allUserSchemas, currentDatabase: "it's") == "TABLE_SCHEMA = 'it''s'")
        #expect(StatsHarvester.mysqlScope(.schemas(["shop", "a'b"]), currentDatabase: "shop") == "TABLE_SCHEMA IN ('shop', 'a''b')")
        #expect(StatsHarvester.mysqlScope(.schemas(["back\\slash"]), currentDatabase: nil) == "TABLE_SCHEMA IN (_utf8mb4 X'6261636b5c736c617368')")
        #expect(StatsHarvester.mysqlScope(.schemas([]), currentDatabase: nil) == "FALSE")
    }
}

@Suite("Statistics harvest over a connection")
struct StatsHarvesterConnectionTests {
    let profile = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func postgresRunsBothViewsScopedAndMapsTheRows() async throws {
        let connection = postgresStatistics()
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .schemas(["shop", "archive"]), now: now
        ).rows
        let statements = connection.statements
        try #require(statements.count == 3)
        #expect(statements.dropFirst().allSatisfy { $0.contains("schemaname IN ('shop', 'archive')") })
        #expect(statements[1].contains("THEN pg_total_relation_size(relid) END AS size_bytes"))
        #expect(records.count == 2)
        let shop = records.first { $0.database == "shop" }
        let archive = records.first { $0.database == "archive" }
        #expect(shop?.rows == 100 && shop?.indexStats == #"{"orders_pkey":{"idxScan":40}}"#)
        #expect(archive?.rows == 5 && archive?.indexStats == #"{"orders_pkey":{"idxScan":0}}"#)
    }

    @Test func mysqlScopesTheTablesViewToTheListedSchemas() async {
        let connection = RecordedConnection(matching: .contains, replies: [RecordedConnection.Reply.rows(
            "information_schema.TABLES",
            columns: ["table_schema", "table_name", "n_rows", "size_bytes"],
            rows: [[.text("shop"), .text("orders"), .int(12), .int(4_096)]]
        )])
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .mysql, scope: .schemas(["shop"]), now: now
        ).rows
        let statements = connection.statements
        #expect(statements.count == 1)
        #expect(statements.first?.contains("TABLE_SCHEMA IN ('shop')") == true)
        #expect(statements.first?.contains("DATABASE()") == false)
        #expect(records.map(\.name) == ["orders"] && records.first?.database == "shop" && records.first?.rows == 12)
    }

    /// The default scope on MySQL is the connection's database when it has
    /// one, as the catalog listing's is, and every user database otherwise.
    @Test func mysqlReadsTheDefaultScopeFromTheConnectionsDatabase() async {
        let tables = RecordedConnection.Reply.rows(
            "information_schema.TABLES",
            columns: ["table_schema", "table_name", "n_rows", "size_bytes"],
            rows: [[.text("shop"), .text("orders"), .int(12), .int(4_096)]]
        )
        let withDatabase = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT DATABASE()", columns: ["current_database"], rows: [[.text("shop")]]), tables,
        ])
        _ = await StatsHarvester.harvest(
            profileID: profile, connection: withDatabase, driver: .mysql, scope: .allUserSchemas, now: now
        )
        #expect(withDatabase.statements.last?.contains("TABLE_SCHEMA = 'shop'") == true)

        let withoutDatabase = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT DATABASE()", columns: ["current_database"], rows: [[.null]]), tables,
        ])
        _ = await StatsHarvester.harvest(
            profileID: profile, connection: withoutDatabase, driver: .mysql, scope: .allUserSchemas, now: now
        )
        #expect(withoutDatabase.statements.last?.contains("TABLE_SCHEMA NOT IN ('mysql'") == true)

        // Not knowing the database is not knowing the scope: nothing is read,
        // rather than the statistics of every database on the server.
        let unknown = RecordedConnection(matching: .contains, replies: [.fails("SELECT DATABASE()"), tables])
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: unknown, driver: .mysql, scope: .allUserSchemas, now: now
        ).rows
        #expect(records.isEmpty)
        #expect(unknown.statements.count == 1)
    }

    @Test func anEngineWithoutStatisticsViewsRunsNothing() async {
        let connection = RecordedConnection(matching: .contains)
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .sqlite, scope: .allUserSchemas, now: now
        ).rows
        #expect(records.isEmpty)
        #expect(connection.statements.isEmpty)
    }

    /// A view the user may not read costs the numbers it holds, not the ones
    /// the other view still answers.
    @Test func aFailingQueryLeavesTheOtherQuerysRows() async {
        let noIndexes = RecordedConnection(
            matching: .contains, replies: [.fails("pg_stat_user_indexes"), postgresTables]
        )
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: noIndexes, driver: .postgres, scope: .allUserSchemas, now: now
        ).rows
        #expect(records.count == 2 && records.allSatisfy { $0.indexStats == nil && $0.rows != nil })
    }

    /// Index counters fold only into tables that were read, so when the tables
    /// query returns nothing the index view is not queried at all.
    @Test func noTableRowsMeanNoIndexQuery() async {
        let noTables = RecordedConnection(
            matching: .contains, replies: [.fails("pg_stat_user_tables"), postgresIndexes]
        )
        #expect(await StatsHarvester.harvest(
            profileID: profile, connection: noTables, driver: .postgres, scope: .allUserSchemas, now: now
        ).rows.isEmpty)
        #expect(noTables.statements.count == 2)
        #expect(!noTables.statements.contains { $0.contains("pg_stat_user_indexes") })
    }

    private func start(
        server: Int64, database: Int64, counting: String = "on", version: String, isStandby: Bool = false
    ) -> RecordedConnection.Reply {
        .rows(
            "FROM pg_stat_database",
            columns: ["counts_since", "server_counts_since", "read_at", "counting", "version", "was_reset", "standby"],
            rows: [[
                .int(max(server, database)), .int(server), .int(1_790_000_000), .text(counting), .text(version),
                database >= server ? .text("yes") : .null, isStandby ? .text("yes") : .null,
            ]]
        )
    }

    private func harvest(
        _ replies: [RecordedConnection.Reply]
    ) async -> (records: [SchemaStatsRecord], countedAt: Date?, statements: [String]) {
        let connection = RecordedConnection(matching: .contains, replies: replies)
        let (records, countedAt) = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .allUserSchemas, now: now
        )
        return (records, countedAt, connection.statements)
    }

    /// Before version 19 the server has one time for all of its counters.
    @Test(arguments: ["150019", "160015", "180004"])
    func serverBefore19HasNoTimePerTable(version: String) async {
        let (records, countedAt, statements) = await harvest([
            start(server: 1_600_000_000, database: 1_700_000_000, version: version), postgresTables, postgresIndexes,
        ])
        #expect(countedAt == Date(timeIntervalSince1970: 1_790_000_000))
        #expect(!statements.dropFirst().contains { $0.contains("stats_reset") })
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.countsSince == Date(timeIntervalSince1970: 1_700_000_000) })
        #expect(records.first?.indexStats == #"{"orders_pkey":{"countsSince":1700000000,"idxScan":40,"wasReset":true}}"#)
    }

    /// There the database gets a new time when its counters are made anew.
    @Test func before15NoResetIsClaimed() async {
        let (records, _, _) = await harvest([
            start(server: 1_600_000_000, database: 1_700_000_000, version: "140019"), postgresTables, postgresIndexes,
        ])
        #expect(records.first?.indexStats == #"{"orders_pkey":{"countsSince":1700000000,"idxScan":40}}"#)
    }

    /// The time of the server is later than the reset, as after a crash.
    @Test func countersThatBeganWithoutAResetSaySo() async {
        let (records, _, statements) = await harvest([
            start(server: 1_700_000_000, database: 1_600_000_000, version: "160015", isStandby: true), postgresTables, postgresIndexes,
        ])
        #expect(records.first?.indexStats == #"{"orders_pkey":{"countsSince":1700000000,"idxScan":40,"isOnStandby":true}}"#)
        #expect(statements.first?.contains("pg_is_in_recovery()") == true)
    }

    /// The time of the database is not taken for a table without one: it also
    /// moves when another table is reset. The time of the server is, and also
    /// for a table with an earlier one.
    @Test func eachTableAndIndexHasItsOwnTimeSince19() async throws {
        let (records, _, statements) = await harvest([
            start(server: 1_600_000_000, database: 1_700_000_000, version: "190000"),
            .rows("pg_stat_user_tables", columns: postgresTableColumns + ["counts_since"], rows: [
                [.text("shop"), .text("orders"), .int(100), .int(7), .int(40), .int(16_384), .int(1_650_000_000)],
                [.text("shop"), .text("lines"), .int(5), .int(1), .int(0), .int(8_192), .null],
            ]),
            .rows("pg_stat_user_indexes", columns: ["schemaname", "relname", "indexrelname", "idx_scan", "index_oid", "counts_since"], rows: [
                [.text("shop"), .text("orders"), .text("orders_pkey"), .int(40), .int(16_412), .int(1_500_000_000)],
                [.text("shop"), .text("lines"), .text("lines_pkey"), .int(0), .int(16_413), .int(1_650_000_000)],
            ]),
        ])
        #expect(statements.dropFirst().allSatisfy { $0.contains("stats_reset") })
        let orders = try #require(records.first { $0.name == "orders" }), lines = try #require(records.first { $0.name == "lines" })
        #expect(orders.countsSince == Date(timeIntervalSince1970: 1_650_000_000))
        #expect(lines.countsSince == Date(timeIntervalSince1970: 1_600_000_000))
        #expect(orders.indexStats == #"{"orders_pkey":{"countsSince":1600000000,"idxScan":40,"oid":16412}}"#)
        #expect(lines.indexStats == #"{"lines_pkey":{"countsSince":1650000000,"idxScan":0,"oid":16413,"wasReset":true}}"#)
    }

    /// The numbers of before `track_counts` was turned off are still there.
    @Test func aServerThatDoesNotCountHasNoTime() async {
        let (records, countedAt, _) = await harvest([
            start(server: 1_600_000_000, database: 1_700_000_000, counting: "off", version: "160015"), postgresTables, postgresIndexes,
        ])
        #expect(records.map(\.seqScan) == [7, 1] && records.allSatisfy { $0.countsSince == nil })
        #expect(records.first?.indexStats == #"{"orders_pkey":{"idxScan":40,"isCounted":false}}"#)
        #expect(countedAt == Date(timeIntervalSince1970: 1_790_000_000))
    }

    @Test func resetTimeIsReadOnce() async {
        let (_, _, statements) = await harvest([
            start(server: 1_600_000_000, database: 1_600_000_000, version: "160015"), postgresTables, postgresIndexes,
        ])
        #expect(statements.count == 3)
        #expect(statements.filter { $0.contains("FROM pg_stat_database") }.count == 1)
    }

    @Test func statisticsAreKeptWhenTheResetTimeIsRefused() async {
        let (records, countedAt, _) = await harvest([.fails("FROM pg_stat_database"), postgresTables, postgresIndexes])
        #expect(countedAt == nil)
        #expect(records.map(\.rows) == [100, 5])
        #expect(records.allSatisfy { $0.countsSince == nil && $0.indexStats != nil })
    }

    @Test func mysqlHasNoCounters() async {
        let connection = RecordedConnection(matching: .contains, replies: [.rows(
            "information_schema.TABLES", columns: ["table_schema", "table_name", "n_rows", "size_bytes"],
            rows: [[.text("shop"), .text("orders"), .int(12), .null]]
        )])
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .mysql, scope: .schemas(["shop"]), now: now
        ).rows
        #expect(connection.statements.count == 1)
        #expect(records.map(\.rows) == [12])
        #expect(records.allSatisfy {
            $0.sizeBytes == nil && $0.seqScan == nil && $0.idxScan == nil && $0.indexStats == nil && $0.countsSince == nil
        })
    }

    @Test func sqlServerRecordsNothing() async {
        let connection = RecordedConnection(matching: .contains)
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .sqlserver, scope: .allUserSchemas, now: now
        ).rows
        #expect(records.isEmpty && connection.statements.isEmpty)
        #expect(!StatsHarvester.reads(.sqlserver) && StatsHarvester.reads(.postgres) && StatsHarvester.reads(.mysql))
    }
}

/// Runs against a real PostgreSQL from `BERRYDB_TEST_POSTGRES`; skipped when
/// the variable is unset.
@Suite("Statistics on Postgres", .serialized, .enabled(if: TestServer.postgres != nil))
struct StatsHarvesterOnPostgresTests {
    /// Without autovacuum, which could analyze a table meanwhile.
    @Test func rowsThatTheServerDoesNotKnowAreLeftOut() async throws {
        let server = TestServer.postgres!
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "statistics", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        let off = "WITH (autovacuum_enabled = false)"
        for sql in [
            "DROP SCHEMA IF EXISTS bd_statistics CASCADE",
            "CREATE SCHEMA bd_statistics",
            "CREATE TABLE bd_statistics.empty (id int) \(off)",
            "CREATE TABLE bd_statistics.analyzed (id int) \(off)",
            "CREATE TABLE bd_statistics.emptied (id int) \(off)",
            "CREATE TABLE bd_statistics.uncounted (id int) \(off)",
            "CREATE TABLE bd_statistics.parted (id int) PARTITION BY RANGE (id)",
            "CREATE TABLE bd_statistics.part PARTITION OF bd_statistics.parted FOR VALUES FROM (0) TO (100) \(off)",
            "INSERT INTO bd_statistics.analyzed VALUES (1), (2), (3)",
            "INSERT INTO bd_statistics.emptied VALUES (1), (2), (3)",
            "INSERT INTO bd_statistics.uncounted VALUES (1), (2), (3)",
            "INSERT INTO bd_statistics.parted VALUES (1), (2)",
            "DELETE FROM bd_statistics.emptied",
            // What the session has not reported yet would come after the reset.
            "SELECT pg_stat_force_next_flush()",
            "SELECT pg_stat_reset_single_table_counters('bd_statistics.uncounted'::regclass)",
            "ANALYZE bd_statistics.analyzed", "ANALYZE bd_statistics.emptied", "ANALYZE bd_statistics.parted",
        ] { try await rows(sql, on: connection) }

        let records = await StatsHarvester.harvest(
            profileID: UUID(), connection: connection, driver: .postgres, scope: .schemas(["bd_statistics"]), now: Date()
        ).rows

        let found = Dictionary(uniqueKeysWithValues: records.map { ($0.name, $0.rows) })
        let expected: [String: Int64?] = [
            "empty": 0, "analyzed": 3, "emptied": 0, "uncounted": nil, "parted": nil, "part": 2,
        ]
        #expect(found == expected)
        #expect(records.allSatisfy { ($0.sizeBytes == nil) == ($0.name == "parted") && $0.seqScan != nil })
        try await rows("DROP SCHEMA IF EXISTS bd_statistics CASCADE", on: connection)
    }
}

@Suite("Statistics in the coordinator")
struct StatsHarvesterCoordinatorTests {
    let profile = UUID()

    private func make(
        clock: ManualClock = ManualClock(), maxConcurrent: Int = 2,
        provider: @escaping HarvestCoordinator.IntrospectorProvider = { _ in ScriptedIntrospector() }
    ) throws -> (BerryStore, HarvestCoordinator) {
        let store = try BerryStore(path: ":memory:")
        return (store, HarvestCoordinator(store: store, introspector: provider, maxConcurrent: maxConcurrent, now: { clock.now }))
    }

    /// `finished` records its marker once the call has returned, so a test can
    /// tell that a refresh came back without awaiting one that might not.
    private func refresh(
        _ coordinator: HarvestCoordinator, _ connection: RecordedConnection, scope: SchemaScope = .allUserSchemas,
        finished: (log: ProviderLog, marker: UUID)? = nil
    ) -> Task<Void, Never> {
        let profile = profile
        return Task {
            await coordinator.requestStatistics(for: profile, place: nil, connection: connection, driver: .postgres, scope: scope)
            finished?.log.append(finished?.marker ?? profile)
        }
    }

    @Test func writesTheHarvestedRowsForTheProfile() async throws {
        let clock = ManualClock()
        let (store, coordinator) = try make(clock: clock)
        let other = UUID()
        try store.replaceSchemaStats(profileID: other, place: nil, rows: [
            SchemaStatsRecord(profileID: other, database: "shop", name: "orders", rows: 1, updatedAt: clock.now),
        ])
        let connection = postgresStatistics()
        await refresh(coordinator, connection).value

        let rows = try store.schemaStats(profileID: profile)
        #expect(rows.map { "\($0.database ?? "").\($0.name)" } == ["archive.orders", "shop.orders"])
        #expect(rows.first { $0.database == "shop" }?.rows == 100)
        #expect(rows.allSatisfy { $0.updatedAt == clock.now })
        #expect(try store.schemaStats(profileID: other).map(\.rows) == [1])
    }

    /// The connection is saved as another one while the refresh runs, so its
    /// own place cannot come from the store.
    @Test func aRefreshKeepsItsDayForThePlaceThatWasOpened() async throws {
        let clock = ManualClock()
        let (store, coordinator) = try make(clock: clock)
        var saved = ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: "db.example.com", port: 5432, database: "shop")
        let opened = saved.placeFingerprint(database: saved.database)
        saved.host = "other.example.com"
        try store.save(saved)
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 2 }
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows(
                "FROM pg_stat_database", columns: ["counts_since", "server_counts_since", "read_at", "counting", "version"],
                rows: [[
                    .int(1_700_000_000), .int(1_700_000_000), .int(Int64(clock.now.timeIntervalSince1970)), .text("on"), .text("160015"),
                ]]
            ),
            postgresTables, postgresIndexes,
        ])
        await coordinator.requestStatistics(for: profile, place: opened, connection: connection, driver: .postgres, scope: .allUserSchemas)
        #expect(try store.schemaStatsDays(profileID: profile, database: "shop", name: "orders").isEmpty)

        saved.host = "db.example.com"
        try store.save(saved)
        #expect(try store.schemaStatsDays(profileID: profile, database: "shop", name: "orders").map(\.rows) == [100])
        let watches = try store.schemaIndexWatches(profileID: profile)
        #expect(watches.map(\.scans) == [0, 40] && watches.allSatisfy { $0.watchedSince == clock.now })
    }

    @Test func aRefreshReplacesTheRowsOfAnEarlierOne() async throws {
        let (store, coordinator) = try make()
        await refresh(coordinator, postgresStatistics()).value
        let shopOnly = RecordedConnection.Reply.rows(
            "pg_stat_user_tables", columns: postgresTableColumns,
            rows: [[.text("shop"), .text("orders"), .int(250), .int(9), .int(9), .int(32_768)]]
        )
        await refresh(coordinator, RecordedConnection(matching: .contains, replies: [shopOnly])).value

        let rows = try store.schemaStats(profileID: profile)
        #expect(rows.map(\.database) == ["shop"] && rows.first?.rows == 250)
    }

    /// Statistics are an enrichment: a refresh that read nothing must not
    /// erase the numbers an earlier one stored.
    @Test func aRefreshThatReadsNothingKeepsTheStoredRows() async throws {
        let (store, coordinator) = try make()
        await refresh(coordinator, postgresStatistics()).value
        let denied = RecordedConnection(matching: .contains, replies: [.fails("pg_stat_user")])
        await refresh(coordinator, denied).value

        #expect(denied.statements.count == 2)
        #expect(try store.schemaStats(profileID: profile).count == 2)
    }

    /// The caller drops a graph cached with the old numbers only when new ones
    /// were written, so an engine without statistics never costs a reload.
    @Test func aRefreshReportsWhetherItReplacedTheRows() async throws {
        let (_, coordinator) = try make()
        let profile = profile
        let wrote = await coordinator.requestStatistics(
            for: profile, place: nil, connection: postgresStatistics(),
            driver: .postgres, scope: .allUserSchemas
        )
        let denied = await coordinator.requestStatistics(
            for: profile, place: nil, connection: RecordedConnection(matching: .contains, replies: [.fails("pg_stat_user")]),
            driver: .postgres, scope: .allUserSchemas
        )
        let unsupported = await coordinator.requestStatistics(
            for: profile, place: nil, connection: RecordedConnection(matching: .contains), driver: .sqlite, scope: .allUserSchemas
        )
        #expect(wrote)
        #expect(!denied)
        #expect(!unsupported)
    }

    @Test func aCancelledCallerWritesNothing() async throws {
        let (store, coordinator) = try make()
        try store.replaceSchemaStats(profileID: profile, place: nil, rows: [
            SchemaStatsRecord(profileID: profile, database: "shop", name: "orders", rows: 1, updatedAt: Date()),
        ])
        let gate = Gate()
        let connection = postgresStatistics(hold: { _ in await gate.wait() })
        let running = refresh(coordinator, connection)
        try await waitUntil { connection.statements.count == 1 }
        running.cancel()
        await running.value
        await gate.open()

        #expect(connection.statements.count == 1)
        #expect(try store.schemaStats(profileID: profile).map(\.rows) == [1])
        let next = postgresStatistics()
        await refresh(coordinator, next).value
        #expect(try store.schemaStats(profileID: profile).count == 2)
    }

    /// A cancel that lands after the tables were read leaves a harvest that
    /// holds rows but not the indexes; it must not be stored as if complete.
    @Test func aCancelWhileReadingTheIndexesWritesNothing() async throws {
        let (store, coordinator) = try make()
        let gate = Gate()
        let connection = RecordedConnection(
            matching: .contains, replies: [postgresTables, postgresIndexes],
            hold: { sql in if sql.contains("pg_stat_user_indexes") { await gate.wait() } }
        )
        let running = refresh(coordinator, connection)
        try await waitUntil { connection.statements.count == 3 }
        running.cancel()
        await running.value
        await gate.open()

        #expect(try store.schemaStats(profileID: profile).isEmpty)
    }

    /// A refresh waits for a slot like a pass does: with two passes running it
    /// reads nothing until one finishes.
    @Test func aRefreshWaitsBehindTwoRunningPasses() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let gate = Gate()
        let log = ProviderLog()
        let (store, coordinator) = try make(provider: { profileID in
            log.append(profileID)
            await gate.wait()
            return fake
        })
        let passes = (0..<2).map { _ in UUID() }
        let running = passes.map { id in Task { await coordinator.request(.userAction, for: id) } }
        try await waitUntil { log.profiles.count == 2 }

        let connection = postgresStatistics()
        let refreshing = refresh(coordinator, connection)
        try await waitUntil { await coordinator.waitingCount == 1 }
        #expect(connection.statements.isEmpty)
        #expect(try store.schemaStats(profileID: profile).isEmpty)

        await gate.open()
        for pass in running { _ = await pass.value }
        await refreshing.value
        #expect(connection.statements.count == 3)
        #expect(try store.schemaStats(profileID: profile).count == 2)
    }

    /// A running refresh holds one of the two slots, so of three requests the
    /// third waits, and starts once the refresh is done.
    @Test func aRunningRefreshTakesOneOfTheTwoSlots() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let passGate = Gate()
        let log = ProviderLog()
        let (_, coordinator) = try make(provider: { profileID in
            log.append(profileID)
            await passGate.wait()
            return fake
        })
        let statisticsGate = Gate()
        let connection = postgresStatistics(hold: { _ in await statisticsGate.wait() })
        let refreshing = refresh(coordinator, connection)
        try await waitUntil { connection.statements.count == 1 }

        let passes = (0..<2).map { _ in UUID() }
        let running = passes.map { id in Task { await coordinator.request(.userAction, for: id) } }
        try await waitUntil { log.profiles.count == 1 }
        try await waitUntil { await coordinator.waitingCount == 1 }
        #expect(log.profiles.count == 1)

        await statisticsGate.open()
        await refreshing.value
        try await waitUntil { log.profiles.count == 2 }
        await passGate.open()
        for pass in running { _ = await pass.value }
    }

    /// A refresh cancelled while it waits for a slot leaves the queue at once,
    /// instead of holding its caller until a slot frees, and never reads.
    @Test func aRefreshCancelledWhileWaitingReturnsAtOnceAndReadsNothing() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let gate = Gate()
        let log = ProviderLog()
        let (store, coordinator) = try make(provider: { profileID in
            log.append(profileID)
            await gate.wait()
            return fake
        })
        let holding = (0..<2).map { _ in Task { await coordinator.request(.userAction, for: UUID()) } }
        try await waitUntil { log.profiles.count == 2 }

        let connection = postgresStatistics()
        let finished = ProviderLog()
        let marker = UUID()
        let refreshing = refresh(coordinator, connection, finished: (finished, marker))
        try await waitUntil { await coordinator.waitingCount == 1 }
        refreshing.cancel()
        try await waitUntil { finished.profiles == [marker] }

        #expect(await coordinator.waitingCount == 0)
        #expect(connection.statements.isEmpty)
        await gate.open()
        for pass in holding { _ = await pass.value }
        #expect(connection.statements.isEmpty)
        #expect(try store.schemaStats(profileID: profile).isEmpty)
    }

    /// With one slot, a leaked slot would stop every later pass and refresh, so
    /// a refresh cancelled while waiting and one cancelled while reading are
    /// followed by a pass and a refresh that both complete.
    @Test func cancelledRefreshesLeaveTheOnlySlotFree() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let holderGate = Gate()
        let log = ProviderLog()
        let holder = UUID()
        let (store, coordinator) = try make(maxConcurrent: 1, provider: { profileID in
            log.append(profileID)
            if profileID == holder { await holderGate.wait() }
            return fake
        })
        let holding = Task { await coordinator.request(.userAction, for: holder) }
        try await waitUntil { log.profiles == [holder] }

        let finished = ProviderLog()
        let waitingMarker = UUID()
        let waitingConnection = postgresStatistics()
        let waiting = refresh(coordinator, waitingConnection, finished: (finished, waitingMarker))
        try await waitUntil { await coordinator.waitingCount == 1 }
        waiting.cancel()
        try await waitUntil { finished.profiles == [waitingMarker] }
        #expect(await coordinator.waitingCount == 0)
        await holderGate.open()
        _ = await holding.value

        let readingGate = Gate()
        let readingConnection = postgresStatistics(hold: { _ in await readingGate.wait() })
        let reading = refresh(coordinator, readingConnection)
        try await waitUntil { readingConnection.statements.count == 1 }
        reading.cancel()
        await reading.value
        await readingGate.open()

        let following = UUID()
        let passFinished = ProviderLog()
        _ = Task {
            _ = await coordinator.request(.userAction, for: following)
            passFinished.append(following)
        }
        try await waitUntil { passFinished.profiles == [following] }
        let lastConnection = postgresStatistics()
        let lastMarker = UUID()
        _ = refresh(coordinator, lastConnection, finished: (finished, lastMarker))
        try await waitUntil { finished.profiles.contains(lastMarker) }

        #expect(waitingConnection.statements.isEmpty)
        #expect(try store.schemaStats(profileID: profile).count == 2)
    }

    /// A refresh whose caller is already cancelled is still granted the free
    /// slot before it can notice; it must hand that slot back unread.
    @Test func aRefreshCancelledBeforeItsGrantReleasesTheSlot() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let (store, coordinator) = try make(maxConcurrent: 1, provider: { _ in fake })
        let connection = postgresStatistics()
        let profile = profile
        let finished = ProviderLog()
        let marker = UUID()
        let refreshing = Task {
            while !Task.isCancelled { await Task.yield() }
            await coordinator.requestStatistics(for: profile, place: nil, connection: connection, driver: .postgres, scope: .allUserSchemas)
            finished.append(marker)
        }
        refreshing.cancel()
        try await waitUntil { finished.profiles == [marker] }
        #expect(connection.statements.isEmpty)

        let following = UUID()
        let passFinished = ProviderLog()
        _ = Task {
            _ = await coordinator.request(.userAction, for: following)
            passFinished.append(following)
        }
        try await waitUntil { passFinished.profiles == [following] }
        let last = postgresStatistics()
        let lastMarker = UUID()
        _ = refresh(coordinator, last, finished: (finished, lastMarker))
        try await waitUntil { finished.profiles.contains(lastMarker) }
        #expect(try store.schemaStats(profileID: profile).count == 2)
    }

    /// A bounded Postgres connection reads a refresh's statistics in one
    /// transaction. The time of the last reset is read in one before it: a
    /// server ends the transaction in which a statement failed.
    @Test func aRefreshReadsItsStatisticsInOneScopeAndCommitsIt() async throws {
        let (_, coordinator) = try make(maxConcurrent: 1, provider: { _ in ScriptedIntrospector() })
        let connection = postgresStatistics(scopesReads: true)

        await refresh(coordinator, connection).value

        let opened = connection.openedScopes
        try #require(opened.count == 2)
        #expect(connection.endedScopes.map(\.commit) == [true, true])
        #expect(connection.calls.map(\.scope) == [opened[0], opened[1], opened[1]])
    }

    /// A refresh ranks as `.statistics`, below every reason a pass is asked
    /// for in the app, so a pass requested after it still starts first.
    @Test func aWaitingPassStartsBeforeAWaitingRefresh() async throws {
        let fake = ScriptedIntrospector(); fake.seed(tables: 1)
        let holderGate = Gate()
        let lateGate = Gate()
        let log = ProviderLog()
        let late = UUID()
        let (_, coordinator) = try make(maxConcurrent: 1, provider: { profileID in
            log.append(profileID)
            await (profileID == late ? lateGate : holderGate).wait()
            return fake
        })
        let holder = UUID()
        let holding = Task { await coordinator.request(.ownDDL, for: holder) }
        try await waitUntil { log.profiles == [holder] }

        let connection = postgresStatistics()
        let refreshing = refresh(coordinator, connection)
        try await waitUntil { await coordinator.waitingCount == 1 }
        let latePass = Task { await coordinator.request(.ownDDL, for: late) }
        try await waitUntil { await coordinator.waitingCount == 2 }

        await holderGate.open()
        try await waitUntil { log.profiles == [holder, late] }
        #expect(connection.statements.isEmpty)
        await lateGate.open()
        _ = await (holding.value, latePass.value)
        await refreshing.value
        #expect(connection.statements.count == 3)
    }
}

@Suite("Reset times on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct StatsResetTimeTests {
    /// The table alone is reset, so that the counters which other suites read
    /// stay. Before version 19 that moves the time of the database.
    @Test(arguments: TestServer.postgresFamily)
    func aResetMovesTheTime(server: TestServer) async throws {
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "resets", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        let reset = """
            SELECT pg_stat_reset_single_table_counters('bd_resets.orders'::regclass),
                   pg_stat_reset_single_table_counters('bd_resets.orders_pkey'::regclass)
            """
        for sql in [
            "DROP SCHEMA IF EXISTS bd_resets CASCADE", "CREATE SCHEMA bd_resets",
            "CREATE TABLE bd_resets.orders (id int PRIMARY KEY)", "INSERT INTO bd_resets.orders VALUES (1)",
            // What the session has not reported yet would come after the reset.
            "SELECT pg_stat_force_next_flush()", reset,
        ] { try await rows(sql, on: connection) }
        func read() async throws -> (table: Date, index: Int64) {
            let records = await StatsHarvester.harvest(
                profileID: UUID(), connection: connection, driver: .postgres, scope: .schemas(["bd_resets"]), now: Date()
            ).rows
            let record = try #require(records.first), json = try #require(record.indexStats)
            let counters = try JSONDecoder().decode([String: SchemaIndexCounters].self, from: Data(json.utf8))
            let index = try #require(counters["orders_pkey"])
            #expect(index.oid != nil)
            return (try #require(record.countsSince), try #require(index.countsSince))
        }
        let before = try await read()
        // The times are compared in whole seconds.
        try await rows("SELECT pg_sleep(1.1)", on: connection)
        try await rows(reset, on: connection)
        let after = try await read()
        #expect(after.table > before.table && after.index > before.index)
        try await rows("DROP SCHEMA IF EXISTS bd_resets CASCADE", on: connection)
    }
}

@Suite("Statistics on Postgres", .enabled(if: TestServer.postgres != nil))
struct StatsHarvesterPostgresTests {
    private func connect() async throws -> PostgresDriverConnection {
        let server = TestServer.postgres!
        return try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "stats", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
    }

    private func exec(_ sql: String, on connection: PostgresDriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    @Test func writesTableAndIndexStatsPerSchemaAndTable() async throws {
        let connection = try await connect()
        defer { Task { await connection.close() } }
        for schema in ["bd_stats_a", "bd_stats_b"] {
            try await exec("DROP SCHEMA IF EXISTS \(schema) CASCADE", on: connection)
            try await exec("CREATE SCHEMA \(schema)", on: connection)
            try await exec("CREATE TABLE \(schema).orders (id int PRIMARY KEY, v int)", on: connection)
            try await exec("CREATE INDEX bd_stats_idx ON \(schema).orders (v)", on: connection)
        }
        try await exec("INSERT INTO bd_stats_a.orders SELECT g, g FROM generate_series(1, 3) g", on: connection)
        try await exec("INSERT INTO bd_stats_b.orders SELECT g, g FROM generate_series(1, 5000) g", on: connection)
        try await exec("ANALYZE bd_stats_a.orders", on: connection)
        try await exec("ANALYZE bd_stats_b.orders", on: connection)

        let store = try BerryStore(path: ":memory:")
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in ScriptedIntrospector() })
        let profile = UUID()
        await coordinator.requestStatistics(
            for: profile, place: nil, connection: connection, driver: .postgres, scope: .schemas(["bd_stats_a", "bd_stats_b"])
        )

        let rows = try store.schemaStats(profileID: profile)
        #expect(rows.map { "\($0.database ?? "").\($0.name)" } == ["bd_stats_a.orders", "bd_stats_b.orders"])
        let small = try #require(rows.first { $0.database == "bd_stats_a" })
        let large = try #require(rows.first { $0.database == "bd_stats_b" })
        #expect((small.sizeBytes ?? 0) > 0)
        #expect((large.sizeBytes ?? 0) > (small.sizeBytes ?? 0))
        #expect(small.rows != nil && small.seqScan != nil && small.idxScan != nil)
        for row in rows {
            #expect(row.indexStats?.contains("\"bd_stats_idx\"") == true)
            #expect(row.indexStats?.contains("\"orders_pkey\"") == true)
        }

        try await exec("DROP SCHEMA IF EXISTS bd_stats_a CASCADE", on: connection)
        try await exec("DROP SCHEMA IF EXISTS bd_stats_b CASCADE", on: connection)
    }
}

@Suite("Statistics on MySQL", .enabled(if: TestServer.mysql != nil))
struct StatsHarvesterMySQLTests {
    @Test func writesTableSizeAndRowsPerSchema() async throws {
        let server = TestServer.mysql!
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "stats", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        func exec(_ sql: String) async throws { for try await _ in connection.execute(sql) {} }
        try await exec("DROP TABLE IF EXISTS bd_stats_harvest_t")
        try await exec("CREATE TABLE bd_stats_harvest_t (id int PRIMARY KEY, v int) ENGINE=InnoDB")
        try await exec("INSERT INTO bd_stats_harvest_t (id, v) VALUES (1, 10), (2, 20)")
        try await exec("ANALYZE TABLE bd_stats_harvest_t")

        let schema = try #require(server.database)
        let records = await StatsHarvester.harvest(
            profileID: UUID(), connection: connection, driver: .mysql, scope: .schemas([schema]), now: Date()
        ).rows
        let table = try #require(records.first { $0.name == "bd_stats_harvest_t" })
        #expect(table.database == schema)
        #expect((table.sizeBytes ?? 0) > 0)
        #expect(table.rows != nil)

        try await exec("DROP TABLE IF EXISTS bd_stats_harvest_t")
    }

    /// MariaDB reports a system-versioned table as `SYSTEM VERSIONED`
    /// (https://mariadb.com/kb/en/information-schema-tables-table/); the
    /// listing keeps it as a table, so its statistics are read too. MySQL has
    /// no such table, so there the test has nothing to do.
    @Test func mariaDBSystemVersionedTablesHaveStatistics() async throws {
        let server = TestServer.mysql!
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "stats", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        var version = ""
        for try await event in connection.execute("SELECT VERSION()") {
            if case let .rows(rows) = event, case let .text(text)? = rows.first?.first { version = text }
        }
        guard version.contains("MariaDB") else { return }
        func exec(_ sql: String) async throws { for try await _ in connection.execute(sql) {} }
        try await exec("DROP TABLE IF EXISTS bd_stats_versioned")
        try await exec("CREATE TABLE bd_stats_versioned (id int PRIMARY KEY) WITH SYSTEM VERSIONING")

        let schema = try #require(server.database)
        let records = await StatsHarvester.harvest(
            profileID: UUID(), connection: connection, driver: .mysql, scope: .schemas([schema]), now: Date()
        ).rows

        #expect(records.contains { $0.database == schema && $0.name == "bd_stats_versioned" })
        try await exec("DROP TABLE IF EXISTS bd_stats_versioned")
    }

    /// The default scope is the connection's database when it has one, and
    /// every database but the server's own four when it has none.
    @Test func theDefaultScopeFollowsTheConnectionsDatabase() async throws {
        let server = TestServer.mysql!
        func connect(database: String?) async throws -> MySQLDriverConnection {
            try await MySQLDriverConnection(config: ConnectionConfig(
                driver: .mysql, name: "stats", host: server.host, port: server.port,
                username: server.username, password: server.password, database: database
            ))
        }
        let schema = try #require(server.database)
        let withDatabase = try await connect(database: schema)
        let withoutDatabase = try await connect(database: nil)
        defer { Task { await withDatabase.close(); await withoutDatabase.close() } }
        func exec(_ sql: String) async throws { for try await _ in withDatabase.execute(sql) {} }
        try await exec("DROP DATABASE IF EXISTS bd_stats_other")
        try await exec("CREATE DATABASE bd_stats_other")
        try await exec("CREATE TABLE bd_stats_other.t (id int PRIMARY KEY) ENGINE=InnoDB")
        try await exec("DROP TABLE IF EXISTS bd_stats_mine")
        try await exec("CREATE TABLE bd_stats_mine (id int PRIMARY KEY) ENGINE=InnoDB")

        let mine = await StatsHarvester.harvest(
            profileID: UUID(), connection: withDatabase, driver: .mysql, scope: .allUserSchemas, now: Date()
        ).rows
        #expect(mine.contains { $0.database == schema && $0.name == "bd_stats_mine" })
        #expect(mine.allSatisfy { $0.database == schema })

        let every = await StatsHarvester.harvest(
            profileID: UUID(), connection: withoutDatabase, driver: .mysql, scope: .allUserSchemas, now: Date()
        ).rows
        #expect(every.contains { $0.database == schema && $0.name == "bd_stats_mine" })
        #expect(every.contains { $0.database == "bd_stats_other" && $0.name == "t" })
        let systemSchemas: Set<String> = ["mysql", "information_schema", "performance_schema", "sys"]
        #expect(!every.contains { systemSchemas.contains($0.database ?? "") })

        try await exec("DROP DATABASE IF EXISTS bd_stats_other")
        try await exec("DROP TABLE IF EXISTS bd_stats_mine")
    }
}
