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
        let records = StatsHarvester.mysqlReading(
            tables: [
                ["table_schema": "shop", "table_name": "orders", "n_rows": "100", "size_bytes": "49152"],
                ["table_schema": "archive", "table_name": "orders", "n_rows": "5", "size_bytes": "16384"],
                ["table_name": "orphan", "n_rows": "1"],
            ],
            profileID: profile, now: now
        ).rows
        #expect(records.count == 2)
        let shop = record(records, "shop", "orders")
        let archive = record(records, "archive", "orders")
        #expect(shop?.rows == 100 && shop?.sizeBytes == 49_152)
        #expect(archive?.rows == 5 && archive?.sizeBytes == 16_384)
        #expect(records.allSatisfy { $0.seqScan == nil && $0.idxScan == nil && $0.indexStats == nil && $0.updatedAt == now })
    }

    /// 0 is what MySQL from 8.0 on answers for each number of such a table.
    @Test func unopenedMyISAMTableHasNoRows() {
        func row(_ name: String, largest: String, version: String = "8.4.13") -> [String: String] {
            [
                "table_schema": "shop", "table_name": name, "n_rows": "0", "size_bytes": "0", "engine": "MyISAM",
                "largest_size": largest, "version": version,
            ]
        }
        let tables = [
            row("gone", largest: "0"), row("empty", largest: "1970324836974591"),
            row("parts", largest: "0", version: "11.8.10-MariaDB"),
        ]
        let columns = tables.map { ["table_schema": "shop", "table_name": $0["table_name"] ?? "", "column_name": "id", "column_type": "int"] }
        let reading = StatsHarvester.mysqlReading(
            tables: tables, columns: StatsHarvester.Answer(rows: columns), profileID: profile, now: now
        )
        #expect(reading.rows.map(\.name) == ["gone", "empty", "parts"])
        #expect(reading.rows.map(\.rows) == [nil, 0, 0] && reading.rows.map(\.sizeBytes) == [nil, 0, 0])
        #expect(reading.rows.map { $0.health?.keys?.map(\.unknown) } == [nil, [.neverUsed], [.neverUsed]])
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 1)])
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
        try #require(statements.count == 4)
        #expect(statements[1...2].allSatisfy { $0.contains("schemaname IN ('shop', 'archive')") })
        #expect(statements[3].contains("WHERE n.nspname IN ('shop', 'archive')"))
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
        #expect(statements.first?.contains("TABLE_SCHEMA IN ('shop')") == true)
        #expect(!statements.contains { $0.contains("DATABASE()") })
        #expect(statements.last?.contains("OBJECT_SCHEMA IN ('shop')") == true)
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
        #expect(withDatabase.statements.count { $0.contains("TABLE_SCHEMA = 'shop'") } == 2)
        #expect(withDatabase.statements.last?.contains("OBJECT_SCHEMA = 'shop'") == true)

        let withoutDatabase = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT DATABASE()", columns: ["current_database"], rows: [[.null]]), tables,
        ])
        _ = await StatsHarvester.harvest(
            profileID: profile, connection: withoutDatabase, driver: .mysql, scope: .allUserSchemas, now: now
        )
        #expect(withoutDatabase.statements.count { $0.contains("TABLE_SCHEMA NOT IN ('mysql'") } == 2)
        #expect(withoutDatabase.statements.last?.contains("OBJECT_SCHEMA NOT IN ('mysql'") == true)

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
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: noIndexes, driver: .postgres, scope: .allUserSchemas, now: now
        )
        #expect(reading.rows.count == 2 && reading.rows.allSatisfy { $0.indexStats == nil && $0.rows != nil })
        #expect(reading.gaps.contains { $0.check == .indexIdle && $0.tables == nil })
    }

    /// Index counters fold only into tables that were read, so when the tables
    /// query returns nothing the index view is not queried at all.
    @Test func noTableRowsMeanNoIndexQuery() async {
        let noTables = RecordedConnection(
            matching: .contains, replies: [.fails("pg_stat_user_tables"), postgresIndexes]
        )
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: noTables, driver: .postgres, scope: .allUserSchemas, now: now
        )
        #expect(reading.rows.isEmpty)
        #expect(reading.gaps.map(\.check) == [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind])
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
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .allUserSchemas, now: now
        )
        return (reading.rows, reading.countedAt, connection.statements)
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
        #expect(statements.filter { $0.contains("pg_stat_user_") }.allSatisfy { $0.contains("stats_reset") })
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
        #expect(statements.count == 4)
        #expect(statements.filter { $0.contains("FROM pg_stat_database") }.count == 1)
    }

    @Test func statisticsAreKeptWhenTheResetTimeIsRefused() async {
        let (records, countedAt, _) = await harvest([.fails("FROM pg_stat_database"), postgresTables, postgresIndexes])
        #expect(countedAt == nil)
        #expect(records.map(\.rows) == [100, 5])
        #expect(records.allSatisfy { $0.countsSince == nil && $0.indexStats != nil })
    }

    // MARK: Keys and upkeep on PostgreSQL

    private static let sequenceColumns = [
        "schemaname", "relname", "column_name", "column_type", "base_type", "min_value", "max_value", "step", "cycles", "unknown",
        "sequence_schema", "sequence_name",
    ]

    private func sequence(
        _ column: String, _ type: String, base: String? = nil, least: Int64 = 1, most: Int64 = .max, step: Int64 = 1, cycles: Bool = false,
        last: Int64?, unknown: String? = nil, of table: String = "orders"
    ) -> (row: [BerryValue], last: [BerryValue]) {
        let name = "\(table)_\(column)_seq"
        return ([
            .text("shop"), .text(table), .text(column), .text(type), base.map(BerryValue.text) ?? .null, .int(least), .int(most),
            .int(step), cycles ? .text("yes") : .null, unknown.map(BerryValue.text) ?? .null, .text("shop"), .text(name),
        ], [.text("shop"), .text(name), last.map(BerryValue.int) ?? .null])
    }

    private static func lastValues(_ rows: [[BerryValue]]) -> RecordedConnection.Reply {
        .rows("pg_sequences", columns: ["schemaname", "sequencename", "last_value"], rows: rows)
    }

    private func keys(_ sequences: [(row: [BerryValue], last: [BerryValue])]) async throws -> [SchemaKeyUse] {
        let (records, _, statements) = await harvest([
            start(server: 1_600_000_000, database: 1_600_000_000, version: "160015"), postgresTables, postgresIndexes,
            .rows("pg_sequence q", columns: Self.sequenceColumns, rows: sequences.map { $0.row }),
            Self.lastValues(sequences.map { $0.last }),
        ])
        #expect(statements.count { $0.contains("pg_sequences") } == 1)
        // A table without a sequence has none, which is not the same as one
        // whose sequences could not be read.
        #expect(records.first { $0.database == "archive" }?.health?.keys == [])
        return try #require(records.first { $0.database == "shop" }?.health?.keys)
    }

    @Test func narrowColumnLimitsAWideSequence() async throws {
        let found = try await keys([
            sequence("id", "integer", last: 2_000_000_000), sequence("a", "shop.code", base: "integer", last: 5),
            sequence("b", "bigint", most: 100, cycles: true, last: 7), sequence("c", "smallint", cycles: true, last: 7),
            sequence("d", "smallint", least: -9_000_000_000, most: -1, step: -1, last: -20), sequence("e", "numeric(5,0)", last: 5),
            sequence("f", "text", last: 5), sequence("g", "numeric(200,0)", last: 5), sequence("h", "numeric(38,0)", last: 5),
        ])
        #expect(found.map(\.column) == ["id", "a", "b", "c", "d", "e", "f", "g", "h"])
        let most = Decimal(Int64.max)
        #expect(found.map(\.limit) == [2_147_483_647, 2_147_483_647, 100, 32_767, -32_768, 99_999, most, most, most])
        #expect(found.map(\.first) == [1, 1, 1, 1, -1, 1, 1, 1, 1])
        // Where the column ends first, the sequence never comes to its end.
        #expect(found.map(\.isCycling) == [false, false, true, false, false, false, false, false, false])
        #expect(found.first?.last == 2_000_000_000 && found.first?.type == "integer" && found[1].type == "shop.code")
    }

    @Test func threeReasonsForNoLastValue() async throws {
        let found = try await keys([
            sequence("a", "integer", last: nil), sequence("b", "integer", last: nil, unknown: "noRight"),
            sequence("c", "integer", last: nil, unknown: "onStandby"), sequence("d", "integer", last: 1),
        ])
        #expect(found.map(\.unknown) == [.neverUsed, .noRight, .onStandby, nil])
        #expect(found.map(\.last) == [nil, nil, nil, 1])
    }

    /// The one that has gone is not in the answer for the last values.
    @Test func sequenceThatHasGoneHasNoReason() async throws {
        let (records, _, _) = await harvest([
            postgresTables, .rows("pg_sequence q", columns: Self.sequenceColumns, rows: [sequence("a", "integer", last: 1).row]),
            Self.lastValues([]),
        ])
        let key = try #require(records.first { $0.database == "shop" }?.health?.keys?.first)
        #expect(key.last == nil && key.unknown == nil)
    }

    /// Reading a last value locks its sequence until the transaction ends.
    @Test func lastValuesAreReadInPartsByName() async throws {
        let names = (0..<2_500).map { String($0) }
        let sequences = names.map { sequence("id", "integer", last: 7, of: $0) }
        let locked = DriverError.cancelled
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("pg_stat_user_tables", columns: ["schemaname", "relname"], rows: names.map { [.text("shop"), .text($0)] }),
            .rows("pg_sequence q", columns: Self.sequenceColumns, rows: sequences.map { $0.row }),
            Self.lastValues(sequences.prefix(1_000).map { $0.last }).once, .fails("pg_sequences", with: locked).once,
            Self.lastValues(sequences.suffix(500).map { $0.last }),
        ], scopesReads: true)
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .allUserSchemas, now: now
        )
        let parts = connection.statements.filter { $0.contains("pg_sequences") }
        #expect(parts.map { $0.components(separatedBy: ", '").count - 1 } == [999, 999, 499])
        #expect(parts.last?.hasSuffix(", '2499_id_seq'))") == true && parts.last?.contains("(schemaname = 'shop' AND") == true)
        #expect(reading.rows.count { $0.health?.keys?.first?.last == 7 } == 1_500)
        #expect(reading.rows.count { $0.health != nil && $0.health?.keys == nil } == 1_000)
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: .tookTooLong, tables: 1_000)])
    }

    /// The locks would last as long as the transaction of the caller.
    @Test func sequencesAreNotReadWithinAnotherScope() async throws {
        let connection = postgresStatistics(scopesReads: true)
        let reading = try await withCatalogReads(on: connection) {
            await StatsHarvester.harvest(
                profileID: profile, connection: connection, driver: .postgres, scope: .allUserSchemas, now: now
            )
        }
        #expect(!connection.statements.contains { $0.contains("pg_sequence") })
        #expect(reading.rows.map(\.sizeBytes) == [16_384, 8_192] && reading.rows.allSatisfy { $0.indexStats != nil })
        #expect(reading.rows.allSatisfy { $0.health != nil && $0.health?.keys == nil })
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: .onlyWhenAsked)])
    }

    /// The rest would wait for as long.
    @Test func twoRefusedPartsEndTheReadingOfLastValues() async throws {
        let sequences = (0..<4_500).map { sequence("c\($0)", "integer", last: 7) }
        let (records, _, statements) = await harvest([
            postgresTables, .rows("pg_sequence q", columns: Self.sequenceColumns, rows: sequences.map { $0.row }), .fails("pg_sequences"),
        ])
        #expect(statements.count { $0.contains("pg_sequences") } == 2)
        #expect(records.map { $0.health?.keys } == [nil, []])
    }

    @Test func namesOfSequencesAreQuoted() {
        #expect(KeyCounters.lastValuesSQL(of: [("b", "x"), ("a'b", "y'"), ("b", "z")]) == """
            SELECT schemaname, sequencename, last_value FROM pg_catalog.pg_sequences \
            WHERE (schemaname = 'a''b' AND sequencename IN ('y''')) OR (schemaname = 'b' AND sequencename IN ('x', 'z'))
            """)
    }

    private func upkeep(
        _ replies: [RecordedConnection.Reply]
    ) async throws -> (health: SchemaTableHealth, reading: StatsReading, statements: [String]) {
        let columns = postgresTableColumns
            + ["dead_rows", "changed_rows", "last_vacuum", "last_analyze", "transaction_age", "last_read"]
        let connection = RecordedConnection(matching: .contains, replies: replies + [
            .rows("pg_stat_user_tables", columns: columns, rows: [[
                .text("shop"), .text("orders"), .int(100), .int(7), .int(40), .int(16_384),
                .int(3), .int(4), .int(1_700_000_005), .int(1_700_000_006), .int(50), .int(1_700_000_007),
            ]]),
            .rows("pg_stat_user_indexes", columns: ["schemaname", "relname", "indexrelname", "idx_scan", "last_scan"], rows: [
                [.text("shop"), .text("orders"), .text("orders_pkey"), .int(40), .int(1_700_000_008)],
            ]),
            .rows("pg_sequence q", columns: Self.sequenceColumns, rows: []),
        ])
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .allUserSchemas, now: now
        )
        return (try #require(reading.rows.first?.health), reading, connection.statements)
    }

    @Test func upkeepAndLastUseAreRead() async throws {
        let (health, reading, statements) = try await upkeep([start(server: 1_600_000_000, database: 1_600_000_000, version: "160015")])
        #expect(health == SchemaTableHealth(
            keys: [], deadRows: 3, changedSinceAnalyze: 4, transactionAge: 50, lastVacuum: 1_700_000_005, lastAnalyze: 1_700_000_006,
            lastRead: 1_700_000_007
        ))
        #expect(reading.rows.first?.indexStats
            == #"{"orders_pkey":{"countsSince":1600000000,"idxScan":40,"lastScan":1700000008,"wasReset":true}}"#)
        #expect(reading.gaps.isEmpty)
        #expect(statements.count { $0.contains("last_idx_scan") } == 2)
        #expect(statements.last?.contains("AND NOT c.relispartition") == true)
    }

    /// Before version 16 there is no such column, and before 14 no row for a
    /// partitioned table.
    @Test func olderServersAreNotAskedForWhatTheyDoNotHave() async throws {
        let (_, _, statements) = try await upkeep([start(server: 1_600_000_000, database: 1_600_000_000, version: "130014")])
        #expect(!statements.contains { $0.contains("last_idx_scan") || $0.contains("relispartition") })
        #expect(!statements.contains { $0.contains("pg_inherits") || $0.contains("is_partition") })
    }

    @Test func aPartitionedTableHasTheSizeOfItsPartitions() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            start(server: 1_600_000_000, database: 1_600_000_000, version: "140010"),
            .rows("pg_stat_user_tables", columns: postgresTableColumns + ["is_partition"], rows: [
                [.text("shop"), .text("events"), .null, .int(0), .int(0), .int(24_576), .null],
                [.text("shop"), .text("events_2026"), .int(100), .int(7), .int(40), .int(24_576), .text("yes")],
            ]),
            postgresIndexes, .rows("pg_sequence q", columns: Self.sequenceColumns, rows: []),
        ])
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .postgres, scope: .schemas(["shop"]), now: now
        )
        #expect(reading.rows.map(\.sizeBytes) == [24_576, 24_576] && reading.rows.map { $0.health?.isPartition } == [nil, true])
        let sql = try #require(connection.statements.first { $0.contains("pg_stat_user_tables") })
        #expect(sql.hasPrefix("WITH RECURSIVE parts(root, id) AS (") && sql.contains("NOT r.relispartition AND n.nspname IN ('shop')"))
        #expect(sql.contains(
            "THEN pg_total_relation_size(relid) WHEN NOT c.relispartition THEN COALESCE(w.size_bytes, 0) END AS size_bytes,"
        ))
        #expect(sql.contains("ON t.oid = c.reltoastrelid\nLEFT JOIN whole w ON w.root = c.oid\nLEFT JOIN parts p ON p.id = c.oid\nWHERE schemaname"))
    }

    /// A standby gives 0 for the first four. The age is that of the primary.
    @Test func aStandbySaysNothingAboutUpkeep() async throws {
        let (health, reading, _) = try await upkeep(
            [start(server: 1_600_000_000, database: 1_600_000_000, version: "160015", isStandby: true)]
        )
        #expect(health == SchemaTableHealth(keys: [], transactionAge: 50, lastRead: 1_700_000_007))
        #expect(reading.gaps == [FindingGap(check: .upkeepBehind, reason: .serverDoesNotCount("pg_is_in_recovery() = true"))])
    }

    /// Each number is then an old one.
    @Test func aServerThatDoesNotCountIsAGap() async throws {
        let (health, reading, _) = try await upkeep([start(server: 1, database: 1, counting: "off", version: "160015")])
        #expect(health == SchemaTableHealth(keys: [], transactionAge: 50))
        #expect(reading.rows.first?.indexStats == #"{"orders_pkey":{"idxScan":40,"isCounted":false}}"#)
        #expect(reading.gaps == [Finding.Check.indexIdle, .upkeepBehind].map {
            FindingGap(check: $0, reason: .serverDoesNotCount("track_counts = off"))
        })
    }

    /// Whether the server is a standby is not known then.
    @Test func refusedCountersKeepTheSizes() async throws {
        let (health, reading, _) = try await upkeep([.fails("FROM pg_stat_database"), .fails("pg_sequence q")])
        #expect(reading.rows.first?.sizeBytes == 16_384 && health == SchemaTableHealth(transactionAge: 50, lastRead: 1_700_000_007))
        #expect(reading.gaps.map(\.check) == [.keyNearLimit, .indexIdle, .upkeepBehind])
        for gap in reading.gaps {
            #expect(gap.reason == .failed("permission denied"))
        }
    }

    // MARK: Keys and indexes on MySQL and MariaDB

    private func readMySQL(
        next: BerryValue = .int(91), rows: Int64 = 90, type: String = "int unsigned", _ replies: [RecordedConnection.Reply] = [],
        counting: Int64 = 1, readOnly: BerryValue = .int(0), version: String = "8.4.13", hold: (@Sendable (String) async -> Void)? = nil
    ) async -> (reading: StatsReading, statements: [String]) {
        let connection = RecordedConnection(matching: .contains, replies: replies + [
            .rows(
                "information_schema.TABLES", columns: ["table_schema", "table_name", "n_rows", "size_bytes", "next_number", "version"],
                rows: [
                    [.text("shop"), .text("orders"), .int(rows), .int(49_152), next, .text(version)],
                    [.text("shop"), .text("notes"), .int(5), .int(16_384), .null, .text(version)],
                ]
            ),
            .rows("information_schema.COLUMNS", columns: ["table_schema", "table_name", "column_name", "column_type"], rows: [
                [.text("shop"), .text("orders"), .text("id"), .text(type)],
            ]),
            .rows("UNIX_TIMESTAMP()", columns: ["read_at", "counting", "read_only"], rows: [
                [.int(1_790_000_000), .int(counting), readOnly],
            ]),
            .rows("SHOW GLOBAL STATUS", columns: ["Variable_name", "Value"], rows: [[.text("Uptime"), .text("86400")]]),
            .rows(
                "table_io_waits_summary_by_index_usage", columns: ["table_schema", "table_name", "index_name", "uses", "not_counting"],
                rows: [[.text("shop"), .text("orders"), .text("PRIMARY"), .int(7), .null]]
            ),
        ], hold: hold)
        let reading = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .mysql, scope: .schemas(["shop"]), now: now
        )
        return (reading, connection.statements)
    }

    /// The start of the server is that of its clock less the time it runs.
    @Test func mysqlReadsKeysAndTheUseOfIndexes() async throws {
        let (reading, statements) = await readMySQL()
        #expect(reading.countedAt == Date(timeIntervalSince1970: 1_790_000_000) && reading.gaps.isEmpty)
        let orders = try #require(reading.rows.first), notes = try #require(reading.rows.last)
        #expect(orders.health?.keys == [
            SchemaKeyUse(column: "id", type: "int unsigned", last: 90, first: 1, limit: 4_294_967_295, isCycling: false),
        ])
        #expect(notes.health?.keys == [])
        #expect(orders.indexStats == #"{"PRIMARY":{"countsSince":1789913600,"idxScan":7,"isStartLoose":true,"oid":0}}"#)
        // For the tables themselves the server gives no such numbers.
        #expect(reading.rows.allSatisfy { $0.seqScan == nil && $0.idxScan == nil && $0.countsSince == nil })
        try #require(statements.count == 5)
        #expect(statements[1] == """
            SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, COLUMN_NAME AS column_name, COLUMN_TYPE AS column_type
            FROM information_schema.COLUMNS WHERE EXTRA LIKE '%auto_increment%' AND TABLE_SCHEMA IN ('shop')
            """)
        #expect(statements[2] == """
            SELECT UNIX_TIMESTAMP() AS read_at, @@performance_schema AS counting, @@GLOBAL.read_only AS read_only
            """)
        #expect(statements[3] == "SHOW GLOBAL STATUS LIKE 'Uptime'")
    }

    /// Its table was not opened since the server started.
    @Test func indexWithoutARowIsUnknownOnMySQL() async {
        let (reading, _) = await readMySQL()
        #expect(reading.rows.last?.name == "notes" && reading.rows.last?.indexStats == nil)
    }

    @Test func performanceSchemaOffIsAGap() async {
        let (reading, statements) = await readMySQL(counting: 0)
        #expect(!statements.contains { $0.contains("performance_schema.") })
        #expect(reading.rows.allSatisfy { $0.indexStats == nil && $0.sizeBytes != nil })
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .serverDoesNotCount("performance_schema = OFF"))])
    }

    /// The server lists new indexes with 0 while it does not count.
    @Test func mysqlThatLeavesOutTablesCountsNone() async {
        let (reading, _) = await readMySQL([.rows(
            "table_io_waits_summary_by_index_usage", columns: ["table_schema", "table_name", "index_name", "uses", "not_counting"],
            rows: [[.text("shop"), .text("orders"), .text("PRIMARY"), .int(0), .text("setup_objects.ENABLED = NO")]]
        )])
        #expect(reading.rows.first?.indexStats
            == #"{"PRIMARY":{"idxScan":0,"isCounted":false,"isStartLoose":true,"oid":0}}"#)
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .serverDoesNotCount("setup_objects.ENABLED = NO"))])
    }

    @Test func mysqlAccountWithoutTheRightKeepsKeysAndSizes() async {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        let denied = DriverError.queryFailed(message: "SELECT command denied to user", code: 1142, fields: fields)
        let (reading, _) = await readMySQL([.fails("table_io_waits_summary_by_index_usage", with: denied)])
        #expect(reading.rows.first?.sizeBytes == 49_152 && reading.rows.first?.health?.keys?.count == 1)
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .missingRight("SELECT on performance_schema"))])
    }

    /// The last case is numbered within another column, for which the server
    /// gives 1 whatever the numbers are.
    @Test func aCounterThatCannotBeToldIsNotZero() async {
        let full = await readMySQL(next: .decimal("18446744073709551615"), type: "bigint(20) unsigned").reading
        #expect(full.rows.first?.health?.keys?.first?.last == Decimal(string: "18446744073709551614"))
        #expect(full.rows.first?.health?.keys?.first?.limit == Decimal(string: "18446744073709551615"))
        let pastItsEnd = await readMySQL(next: .int(129), type: "tinyint(4)").reading
        #expect(pastItsEnd.rows.first?.health?.keys?.first?.last == 127)
        for next in [BerryValue.null, .int(1)] {
            let unused = await readMySQL(next: next, rows: 0).reading
            #expect(unused.rows.first?.health?.keys?.map(\.unknown) == [.neverUsed] && unused.gaps.isEmpty)
            let untold = await readMySQL(next: next, rows: 3).reading
            #expect(untold.rows.first?.health == SchemaTableHealth())
            #expect(untold.gaps == [FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 1)])
        }
        let refused = await readMySQL([.fails("information_schema.COLUMNS")]).reading
        // The store takes gaps to be of a reading only beside a `health`.
        #expect(refused.rows.map(\.health) == [SchemaTableHealth(), SchemaTableHealth()])
        #expect(refused.gaps.map(\.check) == [.keyNearLimit])
    }

    // MARK: A next number that MySQL cut

    private static let expiry = RecordedConnection.Reply.rows(
        "SELECT @@SESSION.information_schema_stats_expiry", columns: ["kept_for"], rows: [[.int(3_600)]]
    )
    private static let isLookedUp = "SET SESSION information_schema_stats_expiry = 0"
    private static let isPutBack = "SET SESSION information_schema_stats_expiry = 3600"

    private static func current(_ next: BerryValue, rows: Int64 = 90, keptFor: Int64 = 0) -> RecordedConnection.Reply {
        .rows(
            "TABLE_NAME IN (", columns: ["table_schema", "table_name", "n_rows", "next_number", "kept_for"],
            rows: [[.text("shop"), .text("orders"), .int(rows), next, .int(keptFor)]]
        )
    }

    private func readCut(
        _ replies: [RecordedConnection.Reply], hold: (@Sendable (String) async -> Void)? = nil
    ) async -> (reading: StatsReading, statements: [String]) {
        await readMySQL(next: .int(.max), type: "bigint unsigned", replies, hold: hold)
    }

    @Test func cutNumberIsLookedUpAgain() async throws {
        let (reading, statements) = await readCut([Self.expiry, Self.current(.decimal("17000000000000000001"))])
        let most = try #require(Decimal(string: "18446744073709551615"))
        #expect(reading.rows.first?.health?.keys == [SchemaKeyUse(
            column: "id", type: "bigint unsigned", last: Decimal(string: "17000000000000000000"), first: 1, limit: most, isCycling: false,
            isLookedUp: true
        )])
        #expect(reading.rows.last?.health?.keys == [] && reading.gaps.isEmpty)
        try #require(statements.count == 9)
        // Only the table that needs it, and the setting only around it.
        #expect(Array(statements[2...5]) == [
            "SELECT @@SESSION.information_schema_stats_expiry AS kept_for", Self.isLookedUp,
            """
            SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, TABLE_ROWS AS n_rows, AUTO_INCREMENT AS next_number,
                   @@SESSION.information_schema_stats_expiry AS kept_for
            FROM information_schema.TABLES WHERE (TABLE_SCHEMA = 'shop' AND TABLE_NAME IN ('orders'))
            """,
            Self.isPutBack,
        ])
    }

    /// A counter can stand at that number.
    @Test func numberThatIsNotCutStays() async {
        let half = await readCut([Self.expiry, Self.current(.int(.max))]).reading
        #expect(half.rows.first?.health?.keys?.first?.last == Decimal(Int64.max) - 1 && half.gaps.isEmpty)
        // The table was emptied since the server kept its numbers.
        let emptied = await readCut([Self.expiry, Self.current(.null, rows: 0)]).reading
        #expect(emptied.rows.first?.health?.keys?.map(\.unknown) == [.neverUsed] && emptied.gaps.isEmpty)
    }

    /// MySQL before 8.0 and MariaDB have no such setting, and a BIGINT ends
    /// with that number.
    @Test(arguments: [
        ("bigint", "8.4.13"), ("bigint(20) unsigned", "5.7.44"), ("bigint(20) unsigned", "11.8.10-MariaDB"),
        ("bigint unsigned", "8.0.11-TiDB-v8.5.0"),
    ])
    func otherNumbersAreReadOnce(type: String, version: String) async {
        let (reading, statements) = await readMySQL(next: .int(.max), type: type, version: version)
        #expect(!statements.contains { $0.contains("information_schema_stats_expiry") })
        #expect(reading.rows.first?.health?.keys?.map(\.last) == [Decimal(Int64.max) - 1])
        #expect(reading.rows.first?.health?.keys?.first?.isLookedUp == false)
    }

    /// The number is then not known, which is not half of all numbers.
    @Test func cutNumberThatCannotBeLookedUpIsAGap() async {
        let refused = Evidence.Reason.failed("permission denied"), number = Self.current(.decimal("17000000000000000001"))
        let cases: [(replies: [RecordedConnection.Reply], reason: Evidence.Reason, sent: [String])] = [
            ([.fails("SELECT @@SESSION.information_schema_stats_expiry"), number], refused, []),
            ([Self.expiry, .fails(Self.isLookedUp), number], refused, [Self.isLookedUp, Self.isPutBack]),
            ([Self.expiry, .fails("TABLE_NAME IN (")], refused, [Self.isLookedUp, Self.isPutBack]),
            ([Self.expiry, .fails("TABLE_NAME IN (", with: DriverError.cancelled)], .tookTooLong, [Self.isLookedUp, Self.isPutBack]),
            // The table has gone since.
            ([Self.expiry, .completes("TABLE_NAME IN (")], .notGiven, [Self.isLookedUp, Self.isPutBack]),
            // Another session answered.
            ([Self.expiry, Self.current(.int(.max), keptFor: 86_400)], .notGiven, [Self.isLookedUp, Self.isPutBack]),
        ]
        for (place, one) in cases.enumerated() {
            let (reading, statements) = await readCut(one.replies)
            #expect(reading.rows.first?.health == SchemaTableHealth() && reading.rows.first?.sizeBytes == 49_152, "case \(place)")
            #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: one.reason, tables: 1)], "case \(place)")
            #expect(statements.filter { $0.hasPrefix("SET ") } == one.sent, "case \(place)")
        }
    }

    @Test func cancelledReadingPutsTheSettingBack() async throws {
        let sent = Gate(), answer = Gate()
        let running = Task {
            await readCut([Self.expiry, Self.current(.int(.max))]) { sql in
                guard sql.contains("TABLE_NAME IN (") else { return }
                await sent.open()
                await answer.wait()
            }.statements
        }
        try await within(hangLimit) { await sent.wait() }
        running.cancel()
        let statements = await running.value
        await answer.open()
        #expect(statements.filter { $0.hasPrefix("SET ") } == [Self.isLookedUp, Self.isPutBack])
    }

    /// The account has a right to another column only.
    @Test func columnThatIsHiddenIsAGap() async {
        let none = RecordedConnection.Reply.rows("information_schema.COLUMNS", columns: ["table_schema", "table_name"], rows: [])
        let hidden = await readMySQL([none]).reading
        #expect(hidden.rows.map { $0.health?.keys } == [nil, []])
        #expect(hidden.gaps == [FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 1)])
        // MySQL gives 1 for a MyISAM table without such a column.
        let without = await readMySQL(next: .int(1), [none]).reading
        #expect(without.rows.map { $0.health?.keys } == [[], []] && without.gaps.isEmpty)
    }

    /// MariaDB 13 gives a word.
    @Test func readOnlyMySQLIsAStandby() async {
        for value in [BerryValue.int(1), .text("ON")] {
            let orders = await readMySQL(readOnly: value).reading.rows.first
            #expect(orders?.indexStats
                == #"{"PRIMARY":{"countsSince":1789913600,"idxScan":7,"isOnStandby":true,"isStartLoose":true,"oid":0}}"#)
        }
        let primary = await readMySQL(readOnly: .text("OFF")).reading.rows.first
        #expect(primary?.indexStats?.contains("isOnStandby") == false)
    }

    @Test func mysqlWithoutAStartHasAGap() async {
        for statement in ["UNIX_TIMESTAMP()", "SHOW GLOBAL STATUS"] {
            let reading = await readMySQL([.fails(statement)]).reading
            #expect(reading.rows.first?.indexStats?.contains("countsSince") == false)
            #expect(reading.countedAt == nil)
            #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .failed("permission denied"))])
        }
    }

    /// The drivers report the time limit of the app as a cancel.
    @Test func timeLimitIsNamedAsOne() async {
        var fields = ServerErrorFields()
        fields.isStop = true
        for error in [DriverError.cancelled, .queryFailed(message: "canceling statement", code: nil, fields: fields)] {
            let reading = await readMySQL([.fails("table_io_waits_summary_by_index_usage", with: error)]).reading
            #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .tookTooLong)])
        }
    }

    /// The empty tables keep their 0, and the one that MySQL cannot open has no
    /// number that the history could show as a change.
    @Test func mysqlHasNoNumbersForATableThatDoesNotOpen() async {
        let version = BerryValue.text("8.4.13")
        let connection = RecordedConnection(matching: .contains, replies: [.rows(
            "information_schema.TABLES",
            columns: ["table_schema", "table_name", "n_rows", "size_bytes", "engine", "largest_size", "version"],
            rows: [
                [.text("shop"), .text("gone"), .int(0), .int(0), .text("MyISAM"), .int(0), version],
                [.text("shop"), .text("empty"), .int(0), .int(1_024), .text("MyISAM"), .int(1_970_324_836_974_591), version],
                [.text("shop"), .text("orders"), .int(0), .int(16_384), .text("InnoDB"), .int(0), version],
            ]
        )])
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .mysql, scope: .schemas(["shop"]), now: now
        ).rows
        #expect(records.map(\.name) == ["gone", "empty", "orders"])
        #expect(records.map(\.rows) == [nil, 0, 0] && records.map(\.sizeBytes) == [nil, 1_024, 16_384])
        let read = connection.statements.first { $0.contains("information_schema.TABLES") } ?? ""
        for column in ["ENGINE AS engine", "MAX_DATA_LENGTH AS largest_size", "VERSION() AS version"] {
            #expect(read.contains(column), "\(column)")
        }
    }

    @Test func sqliteRecordsNothing() async {
        let connection = RecordedConnection(matching: .contains)
        let records = await StatsHarvester.harvest(
            profileID: profile, connection: connection, driver: .sqlite, scope: .allUserSchemas, now: now
        ).rows
        #expect(records.isEmpty && connection.statements.isEmpty)
        #expect(!StatsHarvester.reads(.sqlite))
        #expect([DriverID.postgres, .mysql, .sqlserver].allSatisfy { StatsHarvester.reads($0) })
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
        #expect(records.allSatisfy { $0.sizeBytes != nil && $0.seqScan != nil })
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
            postgresTables, postgresIndexes, .fails("pg_sequence q"),
        ])
        await coordinator.requestStatistics(for: profile, place: opened, connection: connection, driver: .postgres, scope: .allUserSchemas)
        #expect(try store.schemaStatsDays(profileID: profile, database: "shop", name: "orders").isEmpty)

        saved.host = "db.example.com"
        try store.save(saved)
        #expect(try store.schemaStatsDays(profileID: profile, database: "shop", name: "orders").map(\.rows) == [100])
        let watches = try store.schemaIndexWatches(profileID: profile)
        #expect(watches.map(\.scans) == [0, 40] && watches.allSatisfy { $0.watchedSince == clock.now })
        let gaps = try #require(try store.statisticsGaps(profileID: profile))
        #expect(try JSONDecoder().decode([FindingGap].self, from: Data(gaps.utf8)).map(\.check) == [.keyNearLimit])

        // A reading that missed nothing says so.
        await refresh(coordinator, postgresStatistics()).value
        #expect(try store.statisticsGaps(profileID: profile) == "[]")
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

    /// A person learns why there are no numbers, and later that those on the
    /// screen are older than the last try.
    @Test func aRefusedReadingIsKeptBesideTheRows() async throws {
        let clock = ManualClock(), profile = profile
        let (store, coordinator) = try make(clock: clock)
        let saved = ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: "db.example.com", port: 5432, database: "shop")
        try store.save(saved)
        let tables = ["shop", "archive"].map { Compared.table("orders", in: $0, [Compared.column("id", key: true)]) }
        try Compared.record(tables, of: profile, at: clock.now, in: store)
        let here = saved.placeFingerprint(database: "shop"), other = saved.placeFingerprint(database: "other")
        let reason = Evidence.Reason.failed("permission denied")
        let checks = [Finding.Check.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind]
        func read(_ connection: RecordedConnection, at place: String) async -> Bool {
            await coordinator.requestStatistics(
                for: profile, place: place, connection: connection, driver: .postgres, scope: .allUserSchemas
            )
        }
        func report(_ place: String) throws -> FindingsReport {
            try FindingsReport.stored(store, profileID: profile, driver: .postgres, place: place, answers: [], dialect: nil)
        }
        func gaps(_ report: FindingsReport) -> [FindingGap] { report.gaps.filter { checks.contains($0.check) } }
        func refused() -> RecordedConnection { RecordedConnection(matching: .contains, replies: [.fails("pg_stat_user")]) }

        #expect(await read(refused(), at: here) == false)
        let first = try report(here)
        #expect(gaps(first) == checks.map { FindingGap(check: $0, reason: reason) })
        #expect(first.statisticsReadAt == nil && first.statisticsFailure == nil)
        #expect(try gaps(report(other)) == checks.map { FindingGap(check: $0, reason: .notGiven) })

        clock.advance(by: 60)
        let good = clock.now
        #expect(await read(postgresStatistics(), at: here))
        let second = try report(here)
        #expect(second.statisticsReadAt == good && second.statisticsFailure == nil)
        #expect(!second.gaps.contains { $0.reason == reason })

        clock.advance(by: 60)
        #expect(await read(refused(), at: here) == false)
        let third = try report(here)
        #expect(third.statisticsReadAt == good && third.gaps == second.gaps && third.ran == second.ran)
        #expect(third.statisticsFailure == FindingsReport.StatisticsFailure(at: clock.now, reasons: [reason]))
        #expect(third.coverage.statisticsFailure == third.statisticsFailure)

        clock.advance(by: 60)
        #expect(await read(postgresStatistics(), at: here))
        #expect(try report(here).statisticsFailure == nil)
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
        #expect(connection.statements.count == 4)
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
    /// transaction. The time of the last reset is read in one before it, and
    /// the sequences in one after it: a server ends the transaction in which a
    /// statement failed.
    @Test func aRefreshReadsItsStatisticsInOneScopeAndCommitsIt() async throws {
        let (_, coordinator) = try make(maxConcurrent: 1, provider: { _ in ScriptedIntrospector() })
        let connection = postgresStatistics(scopesReads: true)

        await refresh(coordinator, connection).value

        let opened = connection.openedScopes
        try #require(opened.count == 3)
        #expect(connection.endedScopes.map(\.commit) == [true, true, true])
        #expect(connection.calls.map(\.scope) == [opened[0], opened[1], opened[1], opened[2]])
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
        #expect(connection.statements.count == 4)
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

@Suite("Keys on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct StatsHarvesterPostgresKeyTests {
    /// The keys of the tables in `bd_keys`, by table.
    private func keys(on connection: PostgresDriverConnection) async -> (keys: [String: [SchemaKeyUse]], reading: StatsReading) {
        let reading = await StatsHarvester.harvest(
            profileID: UUID(), connection: connection, driver: .postgres, scope: .schemas(["bd_keys"]), now: Date()
        )
        let keys = reading.rows.compactMap { row in row.health?.keys.map { (row.name, $0) } }
        return (Dictionary(keys, uniquingKeysWith: { first, _ in first }), reading)
    }

    /// Without the right to a sequence the server gives NULL, as for one that
    /// was not used.
    @Test(arguments: TestServer.postgresFamily)
    func sequenceOfADefaultFindsItsColumn(server: TestServer) async throws {
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "keys", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        let drops = ["RESET ROLE", "DROP SCHEMA IF EXISTS bd_keys CASCADE", "DROP ROLE IF EXISTS bd_keys_reader"]
        let last: [String: Decimal], reader: (keys: [String: [SchemaKeyUse]], reading: StatsReading)
        let found: (keys: [String: [SchemaKeyUse]], reading: StatsReading)
        do {
            for sql in drops + [
                "CREATE SCHEMA bd_keys",
                "CREATE SEQUENCE bd_keys.wide", "SELECT setval('bd_keys.wide', 2000000000)", "CREATE SEQUENCE bd_keys.later",
                "CREATE TABLE bd_keys.by_default (id int PRIMARY KEY DEFAULT nextval('bd_keys.wide'))",
                "CREATE TABLE bd_keys.by_identity (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, v int)",
                "INSERT INTO bd_keys.by_identity (v) VALUES (1), (2), (3)",
                "CREATE TABLE bd_keys.moved (id serial PRIMARY KEY)", "INSERT INTO bd_keys.moved DEFAULT VALUES",
                "ALTER TABLE bd_keys.moved ALTER id SET DEFAULT nextval('bd_keys.later')",
                "CREATE TABLE bd_keys.parted (id serial, k int) PARTITION BY LIST (k)",
                "CREATE TABLE bd_keys.part PARTITION OF bd_keys.parted FOR VALUES IN (1)", "INSERT INTO bd_keys.parted (k) VALUES (1)",
                "CREATE TABLE bd_keys.plain (id int PRIMARY KEY)",
                "CREATE ROLE bd_keys_reader", "GRANT bd_keys_reader TO CURRENT_USER", "GRANT USAGE ON SCHEMA bd_keys TO bd_keys_reader",
                "GRANT SELECT ON ALL TABLES IN SCHEMA bd_keys TO bd_keys_reader",
            ] { try await rows(sql, on: connection) }
            found = await keys(on: connection)
            last = found.keys.compactMapValues { $0.first?.last }
            try await rows("SET ROLE bd_keys_reader", on: connection)
            reader = await keys(on: connection)
        } catch {
            for sql in drops { _ = try? await rows(sql, on: connection) }
            throw error
        }
        for sql in drops { try await rows(sql, on: connection) }

        #expect(last == ["by_default": 2_000_000_000, "by_identity": 3, "parted": 1])
        #expect(found.keys["by_default"]?.map(\.limit) == [2_147_483_647] && found.keys["by_default"]?.map(\.column) == ["id"])
        // The sequence that the default had before still belongs to the column.
        #expect(found.keys["moved"]?.map(\.unknown) == [.neverUsed])
        #expect(found.keys["part"] == [] && found.keys["plain"] == [])
        #expect(!found.reading.gaps.contains { $0.check == .keyNearLimit })
        // The age of a partitioned table is not that of the oldest row.
        let ages = Dictionary(uniqueKeysWithValues: found.reading.rows.map { ($0.name, $0.health?.transactionAge) })
        #expect(ages["parted"] == .some(nil) && ages.values.allSatisfy { ($0 ?? 0) < 2_000_000_000 })
        #expect(found.reading.rows.allSatisfy { ($0.health?.deadRows == nil) == ($0.name == "parted") })

        for table in ["by_default", "by_identity", "moved", "parted"] {
            #expect(reader.keys[table]?.map(\.unknown) == [.noRight], "\(table)")
        }
    }
}

@Suite("Sizes of partitions on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct StatsHarvesterPartitionTests {
    /// Two levels, with a part in another schema.
    @Test(arguments: TestServer.postgresFamily)
    func theSizeOfATableIsThatOfItsPartitions(server: TestServer) async throws {
        let connection = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "parts", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        defer { Task { await connection.close() } }
        func harvest(_ schemas: [String]) async -> [String: SchemaStatsRecord] {
            let reading = await StatsHarvester.harvest(
                profileID: UUID(), connection: connection, driver: .postgres, scope: .schemas(schemas), now: Date()
            )
            return Dictionary(reading.rows.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let drops = ["DROP SCHEMA IF EXISTS bd_parts CASCADE", "DROP SCHEMA IF EXISTS bd_parts_old CASCADE"]
        let all: [String: SchemaStatsRecord], old: [String: SchemaStatsRecord]
        do {
            for sql in drops + [
                "CREATE SCHEMA bd_parts", "CREATE SCHEMA bd_parts_old",
                "CREATE TABLE bd_parts.events (id int, k int) PARTITION BY LIST (k)",
                "CREATE TABLE bd_parts.events_1 PARTITION OF bd_parts.events FOR VALUES IN (1)",
                "CREATE TABLE bd_parts.events_2 PARTITION OF bd_parts.events FOR VALUES IN (2) PARTITION BY LIST (id)",
                "CREATE TABLE bd_parts_old.events_2_a PARTITION OF bd_parts.events_2 FOR VALUES IN (7)",
                "CREATE TABLE bd_parts.empty (k int) PARTITION BY LIST (k)", "CREATE TABLE bd_parts.plain (id int)",
                "INSERT INTO bd_parts.events SELECT 7, g % 2 + 1 FROM generate_series(1, 5000) g",
            ] { try await rows(sql, on: connection) }
            all = await harvest(["bd_parts", "bd_parts_old"])
            old = await harvest(["bd_parts_old"])
        } catch {
            for sql in drops { _ = try? await rows(sql, on: connection) }
            throw error
        }
        for sql in drops { try await rows(sql, on: connection) }

        let one = try #require(all["events_1"]?.sizeBytes), other = try #require(all["events_2_a"]?.sizeBytes)
        #expect(one > 0 && other > 0)
        // Its table is not in this reading, so it counts by itself.
        #expect(old.keys.sorted() == ["events_2_a"] && old["events_2_a"]?.sizeBytes == other)
        #expect(old["events_2_a"]?.health != nil && old["events_2_a"]?.health?.isPartition == nil)
        guard let events = all["events"] else {
            // Before version 14.
            #expect(all.keys.sorted() == ["events_1", "events_2_a", "plain"])
            #expect(all.values.allSatisfy { $0.health?.isPartition == nil })
            return
        }
        #expect(events.sizeBytes == one + other && events.rows == nil && events.health?.isPartition == nil)
        #expect(all["empty"]?.sizeBytes == 0 && all["plain"]?.health?.isPartition == nil)
        #expect(all["events_2"]?.sizeBytes == nil)
        #expect(["events_1", "events_2", "events_2_a"].allSatisfy { all[$0]?.health?.isPartition == true })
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

@Suite("Keys and indexes on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct StatsHarvesterMySQLKeyTests {
    private static let database = "bd_health"
    private static let reader = "'bd_health_reader'@'%'"

    private func read(as user: String, _ password: String, on server: TestServer) async throws -> StatsReading {
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "health", host: server.host, port: server.port, username: user, password: password,
            database: Self.database
        ))
        let reading = await StatsHarvester.harvest(
            profileID: UUID(), connection: connection, driver: .mysql, scope: .allUserSchemas, now: Date()
        )
        await connection.close()
        return reading
    }

    /// Whatever the server counts, the account without the right to it keeps
    /// the keys and the clock.
    @Test(arguments: TestServer.mysqlFamily)
    func keysAndIndexesAreRead(server: TestServer) async throws {
        let owner = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "health", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in owner.execute(sql) {} }
        }
        let drops = ["DROP DATABASE IF EXISTS \(Self.database)", "DROP USER IF EXISTS \(Self.reader)"]
        let full: StatsReading, limited: StatsReading
        do {
            // After ANALYZE TABLE the number that MySQL keeps of `wide` is cut
            // on every run, see `KeyCounters.isCut`.
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)",
                "CREATE TABLE wide (id bigint unsigned AUTO_INCREMENT PRIMARY KEY, a int, KEY ka (a), KEY kb (a, id)) ENGINE = InnoDB",
                "INSERT INTO wide VALUES (17000000000000000000, 1)", "ANALYZE TABLE wide",
                "SELECT id FROM wide FORCE INDEX (ka) WHERE a = 1",
                "CREATE TABLE fresh (id int AUTO_INCREMENT PRIMARY KEY) ENGINE = InnoDB",
                "CREATE TABLE plain (id int PRIMARY KEY) ENGINE = MyISAM",
                "CREATE TABLE grouped (g int, id int AUTO_INCREMENT, PRIMARY KEY (g, id)) ENGINE = MyISAM",
                "INSERT INTO grouped (g) VALUES (1), (1), (2)", "ANALYZE TABLE grouped",
                "CREATE USER \(Self.reader) IDENTIFIED BY 'berrypass'", "GRANT SELECT ON \(Self.database).* TO \(Self.reader)",
            ])
            full = try await read(as: server.username, server.password, on: server)
            limited = try await read(as: "bd_health_reader", "berrypass", on: server)
        } catch {
            try? await exec(drops)
            await owner.close()
            throw error
        }
        try await exec(drops)
        await owner.close()

        for reading in [full, limited] {
            let keys = Dictionary(uniqueKeysWithValues: reading.rows.map { ($0.name, $0.health?.keys) })
            let wide = try #require(keys["wide"] ?? nil).first
            #expect(wide?.last == Decimal(string: "17000000000000000000") && wide?.limit == Decimal(string: "18446744073709551615"))
            #expect((keys["fresh"] ?? nil)?.map(\.unknown) == [.neverUsed] && keys["plain"] == .some([]) && keys["grouped"] == .some(nil))
            #expect(reading.gaps.contains(FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 1)))
            let readAt = try #require(reading.countedAt)
            #expect(abs(readAt.timeIntervalSinceNow) < 3_600)
        }

        let counters = try full.rows.first { $0.name == "wide" }?.indexStats.map {
            try JSONDecoder().decode([String: SchemaIndexCounters].self, from: Data($0.utf8))
        }
        let refusal = full.gaps.first { $0.check == .indexIdle }?.reason
        if let refusal {
            #expect(refusal == .serverDoesNotCount("performance_schema = OFF") && counters == nil)
            #expect(limited.gaps.contains(FindingGap(check: .indexIdle, reason: refusal)))
        } else {
            let used = try #require(counters?["ka"]), unused = try #require(counters?["kb"])
            #expect(used.idxScan > 0 && unused.idxScan == 0 && used.oid == 0 && used.isStartLoose == true)
            let start = try #require(used.countsSince)
            #expect(TimeInterval(start) <= Date().timeIntervalSince1970 + 5)
            #expect(limited.rows.allSatisfy { $0.indexStats == nil })
            #expect(limited.gaps.contains(FindingGap(check: .indexIdle, reason: .missingRight("SELECT on performance_schema"))))
        }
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
