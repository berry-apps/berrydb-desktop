import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let items = TableRef(name: "items")

private func column(_ name: String, _ type: String, isKey: Bool = false) -> ColumnInfo {
    ColumnInfo(name: name, declaredType: type, isNullable: !isKey, defaultValue: nil, isPrimaryKey: isKey)
}

private func detail(hasKey: Bool) -> TableDetail {
    TableDetail(
        ref: items, columns: [column("id", "bigint", isKey: hasKey), column("note", "text")], indexes: [], foreignKeys: [],
        uniqueKeys: hasKey ? [UniqueKey(name: "items_pkey", columns: ["id"])] : []
    )
}

private func estimate(_ rows: Int64?, bytes: Int64? = nil) -> TableStats {
    TableStats(estimatedRowCount: rows, sizeBytes: bytes, engine: nil, comment: nil)
}

/// The ways and limits, without a server.
@Suite("Cost of a reading")
struct ReadingCostTests {
    private static let filled = TableReading(table: items, measures: [.rows, .filled("note")])
    private static let sample = ReadingWay.sample(rows: 50_000)

    private static func cost(
        rows: Int64?, hasKey: Bool = true, isStored: Bool = true, isProduction: Bool = false, costsMoney: Bool = false,
        pages: PagesOfTable? = nil, takesParameters: Bool = true, of reading: TableReading = filled
    ) -> ReadingCost {
        let evidence = rows == nil ? Evidence(count: .notCounted, reason: .noStatistics) : Evidence(count: .estimate)
        let key: ReadingKey? = pages.map(ReadingKey.pages) ?? (hasKey ? ReadingKey.columns(["id"]) : nil)
        return ReadingCost(
            of: ReadableTable(
                columns: detail(hasKey: hasKey).columns, key: key, isStored: isStored,
                rows: rows, bytes: nil, evidence: evidence, leadingIndexes: [:], takesParameters: takesParameters
            ),
            for: reading, isProduction: isProduction, costsMoney: costsMoney
        )
    }

    @Test func aLargeTableIsOfferedInThreeWays() {
        let cost = Self.cost(rows: 1_234_567)
        #expect(cost.offers == [
            .init(way: Self.sample, rows: 50_000), .init(way: .parts, rows: 1_234_567, parts: 124), .init(way: .whole, rows: 1_234_567),
        ])
        #expect(cost.notOffered.isEmpty)
        #expect(cost.usual == Self.sample)
        #expect(!cost.asksFirst)
    }

    /// A part does not go on in the next partition.
    @Test func eachPartitionHasAPartOfItsOwn() {
        let parts = (0..<1_000).map { PagesOfTable.Part(table: TableRef(name: "items_\($0)"), pages: 10) }
        let cost = Self.cost(rows: 1_000_000, pages: PagesOfTable(parts: parts, rowsPerPage: 100))
        #expect(cost.offers[1].parts == 1_000)
        let one = PagesOfTable(parts: [PagesOfTable.Part(table: items, pages: 201)], rowsPerPage: 100)
        #expect(Self.cost(rows: 20_100, pages: one).offers[1].parts == 3)
    }

    @Test func unknownRowsStayUnknown() {
        let cost = Self.cost(rows: nil)
        #expect(cost.tableRows == nil)
        #expect(cost.rowEvidence.count == .notCounted)
        #expect(cost.offers == [.init(way: Self.sample, rows: 50_000), .init(way: .parts), .init(way: .whole)])
        // It can be a large one.
        #expect(cost.usual == Self.sample)
    }

    @Test func aViewHasOneOffer() {
        for isProduction in [false, true] {
            let cost = Self.cost(rows: nil, hasKey: false, isStored: false, isProduction: isProduction)
            #expect(cost.offers == [.init(way: .whole, notes: [.runsView])])
            #expect(cost.notOffered == [Self.sample: .runsView, .parts: .runsView])
            // It can take any time, so a person chooses.
            #expect(cost.usual == nil)
            #expect(cost.asksFirst == isProduction)
        }
    }

    @Test func valuesOfAViewAreListedOnlyWhereItIsSmall() {
        let values = TableReading(table: items, measures: [.values("note", atMost: 20)])
        for rows in [nil, 100_000] as [Int64?] {
            let cost = Self.cost(rows: rows, hasKey: false, isStored: false, of: values)
            #expect(cost.offers.isEmpty)
            #expect(cost.notOffered == [Self.sample: .runsView, .parts: .runsView, .whole: .groupsWholeColumn])
            #expect(cost.usual == nil)
            #expect(cost.checked(by: .readsTable) == cost)
        }
        let small = Self.cost(rows: 99_999, hasKey: false, isStored: false, of: values)
        #expect(small.offers == [.init(way: .whole, rows: 99_999, notes: [.runsView])])
        #expect(small.usual == nil)
    }

    @Test func aTableWithoutAKeyHasNoParts() {
        let cost = Self.cost(rows: 500_000, hasKey: false)
        #expect(cost.offers.map(\.way) == [Self.sample, .whole])
        #expect(cost.offers.last?.notes == [])
        #expect(cost.notOffered == [.parts: .noKey])
    }

    @Test func aConnectionWithoutParametersReadsNoParts() {
        let count = TableReading(table: items, measures: [.rows])
        let cost = Self.cost(rows: 500_000, takesParameters: false, of: count)
        #expect(cost.offers.map(\.way) == [Self.sample, .whole])
        #expect(cost.notOffered == [.parts: .noParameters])
        #expect(cost.usual == .whole)
        // Another connection would not help.
        #expect(Self.cost(rows: 500_000, hasKey: false, takesParameters: false).notOffered == [.parts: .noKey])
    }

    @Test func aSmallTableIsReadWhole() {
        #expect(Self.cost(rows: 99_999).usual == .whole)
        #expect(Self.cost(rows: 100_000).usual == Self.sample)
        let empty = Self.cost(rows: 0)
        #expect(empty.usual == .whole)
        #expect(empty.offers.map(\.rows) == [0, 0, 0])
        #expect(empty.offers[1].parts == 1)
    }

    @Test func productionStartsWithTheSample() {
        for rows in [10, 5_000_000, nil] as [Int64?] {
            let cost = Self.cost(rows: rows, isProduction: true)
            #expect(cost.usual == Self.sample)
            #expect(cost.asksFirst)
        }
    }

    /// A sample does not tell how many rows a table has.
    @Test func aCountIsNotTakenFromASample() {
        let count = TableReading(table: items, measures: [.rows])
        #expect(Self.cost(rows: 5_000_000, of: count).usual == .parts)
        #expect(Self.cost(rows: 5_000_000, hasKey: false, of: count).usual == .whole)
    }

    /// Reading in parts passes over the rows twice there.
    @Test func aCountThatCostsMoneyIsOneStatement() {
        let count = TableReading(table: items, measures: [.rows]), cost = Self.cost(rows: 5_000_000, costsMoney: true, of: count)
        #expect(cost.usual == .whole)
        #expect(cost.offers.map(\.way) == [Self.sample, .parts, .whole])
    }

    @Test func aServerThatChargesIsAskedOnlyAfterAConfirmation() {
        let cost = Self.cost(rows: 5_000_000, costsMoney: true)
        #expect(cost.asksFirst)
        #expect(cost.offers.map(\.notes) == [[.costsMoney], [.costsMoney], [.costsMoney]])
    }

    /// In parts each group is as small as the part.
    @Test func aWholeColumnIsGroupedOnlyInASmallTable() {
        let values = TableReading(table: items, measures: [.rows, .values("note", atMost: 20)])
        for rows in [nil, 5_000_000] as [Int64?] {
            let cost = Self.cost(rows: rows, of: values)
            #expect(cost.offers.map(\.way) == [Self.sample, .parts])
            #expect(cost.notOffered == [.whole: .groupsWholeColumn])
            #expect(cost.usual == Self.sample)
        }
        let small = Self.cost(rows: 5_000, of: values)
        #expect(small.offers.map(\.way) == [Self.sample, .parts, .whole])
        #expect(small.usual == .whole)
    }

    @Test func aParentIsNamedOnce() {
        let parent = TableRef(name: "shops")
        let measures = ["a", "b"].map { ReadingMeasure.withoutParent(ParentKey(columns: [$0], parent: parent, key: ["id"])) }
        #expect(Self.cost(rows: 10, of: TableReading(table: items, measures: measures)).otherTables == [parent])
    }

    @Test func aPlanThatScansTakesThePartsAway() {
        let cost = Self.cost(rows: 5_000_000)
        let checked = cost.checked(by: .readsTable)
        #expect(checked.offers == [cost.offers[0], cost.offers[2]])
        #expect(checked.notOffered == [.parts: .planReadsAll])
        #expect(checked.usual == Self.sample)
        #expect(cost.checked(by: .seeks) == cost)
        let unseen = cost.checked(by: .notShown)
        #expect(unseen.offers.map(\.notes) == [[], [.planNotShown], []])
        #expect(unseen.usual == cost.usual)
    }

    /// The sample does not answer it.
    @Test func aCountWithoutPartsReadsTheWholeTable() {
        let cost = Self.cost(rows: 5_000_000, of: TableReading(table: items, measures: [.rows]))
        #expect(cost.usual == .parts)
        #expect(cost.checked(by: .readsTable).usual == .whole)
        #expect(cost.checked(by: .notShown).usual == .parts)
    }

    /// The whole table in one statement would read the parent as often.
    @Test func afterAScanOfTheParentOnlyTheSampleIsLeft() {
        let parent = ParentKey(columns: ["note"], parent: TableRef(name: "shops"), key: ["id"])
        let reading = TableReading(table: items, measures: [.withoutParent(parent)])
        for rows in [5_000, 5_000_000] as [Int64] {
            let checked = Self.cost(rows: rows, of: reading).checked(by: .readsParent)
            #expect(checked.offers.map(\.way) == [Self.sample])
            #expect(checked.notOffered == [.parts: .planReadsAll, .whole: .planReadsAll])
            #expect(checked.usual == Self.sample)
        }
    }

    @Test func theUsualLimits() {
        let ways = [Self.sample, .parts, .whole]
        let limits = ways.map { ReadingLimits.usual(for: $0, driver: .postgres, isProduction: false) }
        #expect(limits.map(\.statement) == [.seconds(10), .seconds(10), .seconds(60)])
        #expect(limits.map(\.run) == [.seconds(600), .seconds(600), .seconds(600)])
        #expect(limits.map(\.mostRows) == [50_000, 10_000_000, nil])
        #expect(limits.map(\.rests) == [false, true, false])
        let onFile = ways.map { ReadingLimits.usual(for: $0, driver: .sqlite, isProduction: true) }
        #expect(onFile.map(\.statement) == [.seconds(2), .seconds(2), .seconds(60)])
        #expect(onFile.map(\.rests) == [true, true, true])
    }
}

/// What the catalog is asked, on a scripted server.
@Suite("Cost of a reading from the catalog", .timeLimit(.minutes(5)))
struct ReadingCostCatalogTests {
    private static let filled = TableReading(table: TableRef(database: "public", name: "items"), measures: [.rows, .filled("note")])

    private static func cost(
        _ driver: DriverID, on side: RecordedConnection, reading: TableReading = filled
    ) async throws -> ReadingCost {
        let script = PlanScript(connections: [side])
        let user: any DriverConnection = driver == .sqlserver
            ? SwitchedPlanConnection(database: "shop") : RecordedConnection(matching: .contains)
        let session = await script.session(driver, on: user)
        let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
        let connection = ReadingConnection(session: session, connections: pool, turns: ServerTurns())
        do {
            let cost = try await reading.cost(on: session, by: connection)
            await pool.closeAll()
            return cost
        } catch {
            await pool.closeAll()
            throw error
        }
    }

    // MARK: PostgreSQL

    private static func relation(
        _ name: String, _ kind: String = "r", isHeap: Bool = true, pages: Int64 = 100, pagesThen: Int64? = nil,
        isRoot: Bool = false, canBeSelected: Bool = true, hasRowSecurity: Bool = false
    ) -> [BerryValue] {
        [
            .text("public"), .text(name), .text(kind), .bool(isHeap), .int(pages), .int(pagesThen ?? pages), .bool(isRoot),
            .bool(canBeSelected), .bool(hasRowSecurity), .int(16_384),
        ]
    }

    private static func postgres(
        _ relations: [[BerryValue]], version: String = "16.4", hasKey: Bool = false, stats: TableStats? = estimate(500_000)
    ) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: [
                .rows("pg_inherits", columns: ["n", "r", "k", "h", "p", "t", "o", "s", "l", "f"], rows: relations),
                .rows("SHOW server_version", columns: ["server_version"], rows: [[.text(version)]]),
            ],
            tableDetail: detail(hasKey: hasKey), tableStats: stats
        )
    }

    @Test func postgresIsAskedForItsCatalogAlone() async throws {
        let side = Self.postgres([Self.relation("items", isRoot: true)])

        let cost = try await Self.cost(.postgres, on: side)

        #expect(side.statements == [
            """
            WITH RECURSIVE tree(id) AS (
                SELECT '"public"."items"'::regclass::oid
                UNION
                SELECT i.inhrelid FROM tree JOIN pg_catalog.pg_inherits i ON i.inhparent = tree.id
            )
            SELECT n.nspname::text, c.relname::text, c.relkind::text, coalesce(a.amname = 'heap', false),
                   CASE WHEN c.relkind IN ('r', 'm')
                        THEN pg_catalog.pg_relation_size(c.oid) / pg_catalog.current_setting('block_size')::bigint ELSE 0 END,
                   CASE WHEN c.relkind IN ('r', 'm') THEN c.relpages::bigint ELSE 0 END,
                   c.oid = '"public"."items"'::regclass,
                   pg_catalog.has_schema_privilege(n.oid, 'USAGE') AND pg_catalog.has_table_privilege(c.oid, 'SELECT'),
                   pg_catalog.row_security_active(c.oid), pg_catalog.pg_relation_filenode(c.oid)::bigint
            FROM tree
            JOIN pg_catalog.pg_class c ON c.oid = tree.id
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_am a ON a.oid = c.relam
            ORDER BY c.oid
            """,
            "SHOW server_version",
        ])
        #expect(side.calls.filter { $0.entryPoint == .tableStats }.count == 1)
        #expect(cost.tableRows == 500_000)
        #expect(cost.rowEvidence.readAt != nil)
    }

    private static func expectParts(
        _ isOffered: Bool, on side: RecordedConnection, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let ways = try await cost(.postgres, on: side).offers.map(\.way)
        #expect(ways.contains(.parts) == isOffered, sourceLocation: sourceLocation)
    }

    /// Without a key, by the pages, from version 14 on.
    @Test func aPostgresTableWithoutAKeyIsReadByItsPages() async throws {
        let table = [Self.relation("items", isRoot: true)]
        try await Self.expectParts(true, on: Self.postgres(table))
        try await Self.expectParts(false, on: Self.postgres(table, version: "12.22"))
        try await Self.expectParts(false, on: Self.postgres([Self.relation("items", isHeap: false, isRoot: true)]))
    }

    /// The condition on the pages names a column that such a login has no
    /// right on. With a key none is needed.
    @Test func aLoginWithRightsOnColumnsReadsByTheKey() async throws {
        let table = [Self.relation("items", isRoot: true, canBeSelected: false)]
        try await Self.expectParts(false, on: Self.postgres(table))
        try await Self.expectParts(true, on: Self.postgres(table, hasKey: true))
    }

    /// Analyzed when it had 10 rows on one page, and filled since.
    @Test func aTableThatGrewSinceItsStatisticsIsUnknown() async throws {
        let grown = [Self.relation("items", pages: 500_000, pagesThen: 1, isRoot: true)]
        let cost = try await Self.cost(.postgres, on: Self.postgres(grown, stats: estimate(10, bytes: 4_096_000_000)))
        #expect(cost.tableRows == nil)
        #expect(cost.tableBytes == 4_096_000_000)
        #expect(cost.rowEvidence.count == .notCounted)
        #expect(cost.rowEvidence.reason == .noStatistics)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .parts, .whole])
        #expect(cost.usual == .sample(rows: 50_000))
    }

    /// Free space is read as well.
    @Test func aTableThatIsMostlyEmptyIsNotSmall() async throws {
        let emptied = [Self.relation("items", pages: 500_000, isRoot: true)]
        let cost = try await Self.cost(.postgres, on: Self.postgres(emptied, stats: estimate(10)))
        #expect(cost.tableRows == nil)
        let small = [Self.relation("items", pages: 40, pagesThen: 20, isRoot: true)]
        let whole = try await Self.cost(.postgres, on: Self.postgres(small, stats: estimate(2_000)))
        #expect(whole.usual == .whole)
    }

    /// As many rows on a page as when the server counted them.
    @Test func aPartIsSizedByTheTimeOfTheStatistics() async throws {
        let grown = [Self.relation("items", pages: 10_000, pagesThen: 1_000, isRoot: true)]
        let cost = try await Self.cost(.postgres, on: Self.postgres(grown, stats: estimate(100_000)))
        let parts = try #require(cost.offers.first { $0.way == .parts })
        #expect(parts.parts == 100)
    }

    /// The rights and the row security of the parent would not count.
    @Test func partitionsAreReadByThemselvesOnlyWhereThatChangesNothing() async throws {
        let root = Self.relation("items", "p", pages: 0, isRoot: true)
        let first = Self.relation("items_1"), second = Self.relation("items_2")
        try await Self.expectParts(true, on: Self.postgres([root, first, second]))
        try await Self.expectParts(false, on: Self.postgres([root, first, Self.relation("items_2", canBeSelected: false)]))
        try await Self.expectParts(false, on: Self.postgres([root, first, Self.relation("items_2", hasRowSecurity: true)]))
        let guarded = Self.relation("items", "p", pages: 0, isRoot: true, hasRowSecurity: true)
        try await Self.expectParts(false, on: Self.postgres([guarded, first, second]))
        // Its own rules are those that hold for it anyway.
        try await Self.expectParts(true, on: Self.postgres([Self.relation("items", isRoot: true, hasRowSecurity: true)]))
    }

    /// The key of the partitioned table covers all of its rows.
    @Test func partitionsThatCannotBeReadLeaveTheKey() async throws {
        let relations = [Self.relation("items", "p", pages: 0, isRoot: true), Self.relation("items_1", canBeSelected: false)]
        try await Self.expectParts(true, on: Self.postgres(relations, hasKey: true))
    }

    /// A key and the statistics of a table say nothing about the rows of the
    /// tables that inherit from it.
    @Test func aTableWithHeirsIsNotTakenForSmall() async throws {
        let relations = [Self.relation("items", isRoot: true), Self.relation("old_items", canBeSelected: false)]
        let side = Self.postgres(relations, hasKey: true, stats: estimate(0))
        let cost = try await Self.cost(.postgres, on: side)
        #expect(cost.tableRows == nil)
        #expect(cost.rowEvidence.reason == .notGiven)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(!side.calls.contains { $0.entryPoint == .tableStats })
    }

    @Test func aPostgresViewIsNotStored() async throws {
        for relations in [
            [Self.relation("items", "v", isHeap: false, pages: 0, isRoot: true)],
            [Self.relation("items", "f", isHeap: false, pages: 0, isRoot: true)],
            [Self.relation("items", "p", pages: 0, isRoot: true), Self.relation("far", "f", isHeap: false, pages: 0)],
        ] {
            let cost = try await Self.cost(.postgres, on: Self.postgres(relations, stats: estimate(nil)))
            #expect(cost.offers.map(\.way) == [.whole])
            #expect(cost.offers.last?.notes == [.runsView])
        }
    }

    @Test func aTableWithoutStatisticsIsUnknown() async throws {
        let table = [Self.relation("items", isRoot: true)]
        let cost = try await Self.cost(.postgres, on: Self.postgres(table, stats: estimate(nil, bytes: 819_200)))
        #expect(cost.tableRows == nil)
        #expect(cost.tableBytes == 819_200)
        #expect(cost.rowEvidence.count == .notCounted)
        #expect(cost.rowEvidence.reason == .noStatistics)
    }

    // MARK: MySQL and SQL Server

    /// What the drivers send for their part is theirs; nothing is added.
    @Test(arguments: [DriverID.mysql, .sqlserver])
    func theOthersAreAskedByTheirDriversAlone(driver: DriverID) async throws {
        let side = RecordedConnection(matching: .contains, tableDetail: detail(hasKey: true), tableStats: estimate(500_000, bytes: 4096))
        let cost = try await Self.cost(driver, on: side)
        #expect(side.statements.filter { $0.contains("items") }.isEmpty, "\(side.statements)")
        #expect(cost.tableRows == 500_000)
        #expect(cost.tableBytes == 4096)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .parts, .whole])
        #expect(cost.leadingIndexes == nil)
    }

    /// It can be a number from before the table was filled.
    @Test(arguments: [DriverID.mysql, .sqlserver])
    func anEstimateOfNoRowsIsUnknown(driver: DriverID) async throws {
        let side = RecordedConnection(matching: .contains, tableDetail: detail(hasKey: true), tableStats: estimate(0, bytes: 16_384))
        let cost = try await Self.cost(driver, on: side)
        #expect(cost.tableRows == nil)
        #expect(cost.tableBytes == 16_384)
        #expect(cost.rowEvidence.reason == .notGiven)
    }

    // MARK: SQLite and libSQL

    private static let create = "CREATE TABLE items (id INTEGER PRIMARY KEY, note TEXT)"

    private static func libSQL(_ span: [BerryValue], kind: String = "table", text: String = create) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: [
                .rows("sqlite_schema", columns: ["type", "sql"], rows: [[.text(kind), .text(text)]]),
                .rows("MAX(", columns: ["first", "last"], rows: [span]),
            ],
            tableDetail: detail(hasKey: false), tableStats: estimate(7)
        )
    }

    private static let plain = TableReading(table: items, measures: [.rows, .filled("note")])

    @Test func sqliteIsNotCountedForItsCost() async throws {
        let side = Self.libSQL([.int(11), .int(500_010)])
        let cost = try await Self.cost(.libsql, on: side, reading: Self.plain)
        #expect(side.statements == [
            "SELECT type, sql FROM sqlite_schema WHERE type IN ('table', 'view') AND name = 'items'",
            #"SELECT (SELECT MIN(c."rowid") FROM "items" AS c), (SELECT MAX(c."rowid") FROM "items" AS c)"#,
        ])
        #expect(!side.calls.contains { $0.entryPoint == .tableStats })
        #expect(cost.tableRows == 500_000)
        #expect(cost.rowEvidence.count == .estimate)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .parts, .whole])
        // The session names no server on this Mac.
        #expect(cost.asksFirst)
    }

    @Test func numbersThatAreFarApartTellNoRows() async throws {
        for first in [-9_000_000_000_000_000_000, 1] as [Int64] {
            let side = Self.libSQL([.int(first), .int(9_000_000_000_000_000_000)])
            let cost = try await Self.cost(.libsql, on: side, reading: Self.plain)
            #expect(cost.tableRows == nil)
            #expect(cost.rowEvidence.count == .notCounted)
        }
        let empty = try await Self.cost(.libsql, on: Self.libSQL([.null, .null]), reading: Self.plain)
        #expect(empty.tableRows == 0)
        #expect(empty.rowEvidence.count == .exact)
    }

    @Test func aSQLiteTableWithoutNumbersIsUnknown() async throws {
        let side = Self.libSQL([.int(1), .int(2)], text: "CREATE TABLE items (id TEXT PRIMARY KEY, note TEXT) WITHOUT ROWID")
        let cost = try await Self.cost(.libsql, on: side, reading: Self.plain)
        #expect(cost.tableRows == nil)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(side.statements.count == 1)
    }

    /// The server does not tell the version of its schema, which VACUUM changes
    /// with the numbers of the rows.
    @Test func numbersThatCanChangeUnnoticedAreNotReadInParts() async throws {
        let side = Self.libSQL([.int(11), .int(500_010)], text: "CREATE TABLE items (id BIGINT, note TEXT)")
        let cost = try await Self.cost(.libsql, on: side, reading: Self.plain)
        #expect(cost.tableRows == 500_000)
        #expect(cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(cost.notOffered == [.parts: .noKey])
    }

    /// The key of a table without the number of a row. SQLite looks up its
    /// largest value, since a BLOB stands behind all others.
    @Test func aSQLiteKeyThatEndsWithABlobIsNotReadInParts() async throws {
        func cost(largest: String, key: String = "PRIMARY KEY (id)") async throws -> (cost: ReadingCost, statements: [String]) {
            let table = "CREATE TABLE items (id BIGINT NOT NULL, note TEXT, \(key)) WITHOUT ROWID"
            let known = detail(hasKey: true)
            let side = RecordedConnection(
                matching: .contains,
                replies: [
                    .rows("sqlite_schema", columns: ["type", "sql"], rows: [[.text("table"), .text(table)]]),
                    .rows("typeof(", columns: ["type"], rows: [[.text(largest)]]),
                ],
                // SQLite gives the key of a table no name.
                tableDetail: TableDetail(
                    ref: known.ref, columns: known.columns, indexes: [], foreignKeys: [], uniqueKeys: [UniqueKey(name: nil, columns: ["id"])]
                )
            )
            return (try await Self.cost(.libsql, on: side, reading: Self.plain), side.statements)
        }

        let blob = try await cost(largest: "blob")
        #expect(blob.statements.last == #"SELECT typeof(MAX(c."id")) FROM "items" AS c"#)
        #expect(blob.cost.offers.map(\.way) == [.sample(rows: 50_000), .whole])
        #expect(blob.cost.notOffered == [.parts: .noKey])
        let number = try await cost(largest: "integer")
        #expect(number.cost.offers.map(\.way) == [.sample(rows: 50_000), .parts, .whole])
        // The index has the rows in another order than the column.
        let other = try await cost(largest: "integer", key: "PRIMARY KEY (id COLLATE NOCASE)")
        #expect(other.cost.notOffered == [.parts: .noKey])
        #expect(!other.statements.contains { $0.contains("typeof(") })
    }

    /// Everything that the driver sends for a file, its own statements
    /// included.
    @Test func costSendsNoReadOfRows() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-cost-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: file.path))
        for sql in [
            Self.create, "CREATE INDEX items_note ON items (note)", "CREATE VIEW notes AS SELECT note FROM items",
            "INSERT INTO items (id, note) VALUES (5, 'a'), (6, 'b'), (9, NULL)",
        ] {
            try await rows(sql, on: session.connection)
        }
        let pool = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
        let connection = ReadingConnection(session: session, connections: pool, turns: ServerTurns())
        let heard = Heard()

        let cost = try await StatementText.$listener.withValue({ heard.add($0) }) {
            try await Self.plain.cost(on: session, by: connection)
        }
        let view = try await TableReading(table: TableRef(name: "notes"), measures: [.rows]).cost(on: session, by: connection)
        await pool.closeAll()
        await manager.close(session.id)

        // A PRAGMA reads the schema, and a query of the schema has the name
        // as a text.
        #expect(heard.texts.filter { $0.contains(#""items""#) && !$0.hasPrefix("PRAGMA ") } == [
            #"SELECT (SELECT MIN(c."rowid") FROM "items" AS c), (SELECT MAX(c."rowid") FROM "items" AS c)"#,
        ])
        #expect(!heard.texts.contains { $0.contains("dbstat") })
        #expect(cost.tableRows == 5)
        #expect(cost.leadingIndexes == ["note": "items_note"])
        #expect(cost.usual == .whole)
        #expect(view.offers == [.init(way: .whole, notes: [.runsView])])
        #expect(view.rowEvidence.reason == .viewHoldsNoRows)
    }
}

/// The connection of the whole app that a cost opens.
@Suite("Connection of a cost", .timeLimit(.minutes(5)))
struct ReadingCostConnectionTests {
    @Test func whoAsksForACostCanCloseItsConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-cost-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: file.path))
        try await rows("CREATE TABLE items (id INTEGER PRIMARY KEY, note TEXT)", on: session.connection)

        _ = try await TableReading(table: items, measures: [.rows]).cost(on: session)
        let isOpen = await PlanConnections.reading.isCached(sessionID: session.id)
        await session.closeReadingConnection()
        let staysOpen = await PlanConnections.reading.isCached(sessionID: session.id)
        await manager.close(session.id)

        #expect(isOpen)
        #expect(!staysOpen)
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Cost of a reading on servers", .serialized, .enabled(if: !StopTarget.servers.isEmpty))
struct ReadingCostServerTests {
    /// No statement names the table but as a text to look up in the catalog.
    @MainActor
    @Test(arguments: StopTarget.servers)
    func costSendsNoReadOfRows(_ target: StopTarget) async throws {
        try await target.withTable { session, name in
            let schema: String? = switch target.driver {
            case .postgres: "public"
            case .sqlserver: "dbo"
            default: session.config.database
            }
            let pool = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
            let connection = ReadingConnection(session: session, connections: pool, turns: ServerTurns())
            let reading = TableReading(table: TableRef(database: schema, name: name), measures: [.rows, .filled("v")])
            let heard = Heard()
            let answer: Result<ReadingCost, any Error>
            do {
                answer = .success(try await StatementText.$listener.withValue({ heard.add($0) }) {
                    try await reading.cost(on: session, by: connection)
                })
            } catch {
                answer = .failure(error)
            }
            await pool.closeAll()

            let cost = try answer.get()
            #expect(!heard.texts.isEmpty)
            let naming = heard.texts.filter { $0.replacing(#/'(?:[^']|'')*'/#, with: "").contains(name) && !$0.hasPrefix("SHOW ") }
            #expect(naming.isEmpty, "\(naming)")
            #expect(cost.offers.last?.way == .whole)
            #expect(cost.offers.first?.way == .sample(rows: 50_000))
        }
    }
}

/// Plans of recorded statements with the names that a reading gives the
/// tables.
@Suite("Plan of a part")
struct PartPlanTests {
    private static let range = "SELECT * FROM orders AS c WHERE id BETWEEN 100 AND 2000"
    private static let scan = "SELECT * FROM orders AS c WHERE product_id = 7"

    private static func part(_ raw: RawPlan, _ sql: String, _ objects: [SchemaObject] = [], driver: DriverID, rows: Int = 10_000) -> PartPlan {
        guard case .plan(let graph, _)? = PlanReader.read(raw, statement: sql, objects: objects, driver: driver) else {
            return PartPlan(nil, rows: rows)
        }
        return PartPlan(graph, rows: rows)
    }

    @Test(arguments: MySQLPlanFixture.servers)
    func onMySQL(server: String) throws {
        let answers = try #require(try MySQLPlanFixture.all[server]?.get()).answers
        func plan(_ name: String, _ sql: String) throws -> PartPlan {
            var answer = try #require(answers[name])
            answer.text = answer.text.replacingOccurrences(of: #""table_name": "orders""#, with: #""table_name": "c""#)
            return Self.part(answer.plan, sql, MySQLPlanWorkload.objects, driver: .mysql)
        }
        #expect(try plan("key-range", Self.range) == .seeks)
        #expect(try plan("scan-filter", Self.scan) == .readsTable)
    }

    @Test func onSQLServer() throws {
        let answers = try SQLServerPlanFixture.all.get().answers
        func plan(_ name: String, _ sql: String) throws -> PartPlan {
            let document = try #require(answers[name]).document
                .replacingOccurrences(of: #"Table="[orders]""#, with: #"Table="[orders]" Alias="[c]""#)
            return Self.part(SQLServerPlanFixture.raw(document), sql, driver: .sqlserver)
        }
        #expect(try plan("key-range", Self.range) == .seeks)
        #expect(try plan("scan-filter", Self.scan) == .readsTable)
    }

    @Test(arguments: PostgresPlanFixture.servers)
    func onPostgres(server: String) throws {
        func plan(_ name: String) throws -> PartPlan {
            let document = try PostgresPlanFixture(name, server).estimated
                .replacingOccurrences(of: #""Alias": "orders""#, with: #""Alias": "c""#)
            return Self.part(PostgresPlanFixture.raw(document), "", driver: .postgres)
        }
        #expect(try plan("one-step-by-index") == .seeks)
        #expect(try plan("one-step") == .readsTable)
    }

    /// The first rows of a part are found, and then a parent is read.
    private static func withParent(_ scan: String, alias: String = "p", rows: Int) -> RawPlan {
        PostgresPlanFixture.raw("""
            [{"Plan": {"Node Type": "Hash Join", "Join Type": "Anti", "Startup Cost": 1, "Total Cost": 9, "Plan Rows": 1, "Plans": [
              {"Node Type": "Tid Range Scan", "Parent Relationship": "Outer", "Relation Name": "items", "Alias": "c",
               "Startup Cost": 0, "Total Cost": 5, "Plan Rows": 10000, "TID Cond": "((ctid >= '(9,0)'::tid) AND (ctid < '(99,0)'::tid))"},
              {"Node Type": "Hash", "Parent Relationship": "Inner", "Startup Cost": 1, "Total Cost": 1, "Plan Rows": \(rows), "Plans": [
                {"Node Type": "\(scan)", "Parent Relationship": "Outer", "Relation Name": "shops", "Alias": "\(alias)",
                 "Startup Cost": 0, "Total Cost": 1, "Plan Rows": \(rows)}]}]}}]
            """)
    }

    /// A small parent is read faster than it is searched for each row.
    @Test func aParentLargerThanThePartIsReadTooOften() {
        #expect(Self.part(Self.withParent("Seq Scan", rows: 500), "", driver: .postgres) == .seeks)
        #expect(Self.part(Self.withParent("Seq Scan", rows: 500_000), "", driver: .postgres) == .readsParent)
        #expect(Self.part(Self.withParent("Seq Scan", alias: "p_1", rows: 500_000), "", driver: .postgres) == .readsParent)
        #expect(Self.part(Self.withParent("Seq Scan", rows: 500), "", driver: .postgres, rows: 100) == .readsParent)
    }

    /// The parent is read once for each row, which the server either does not
    /// say, or says of the rows that are left after the comparison.
    private static let lookup = "SELECT c.id, (SELECT count(*) FROM orders AS p WHERE p.product_id = c.id) FROM products AS c WHERE c.id <= 20"

    @Test(arguments: MySQLPlanFixture.servers)
    func aParentReadForEachRowIsReadTooOftenOnMySQL(server: String) throws {
        var answer = try #require(try MySQLPlanFixture.all[server]?.get().answers["subquery-in-output"])
        for name in ["table_name", "alias"] {
            answer.text = answer.text
                .replacingOccurrences(of: "\"\(name)\": \"p\"", with: "\"\(name)\": \"c\"")
                .replacingOccurrences(of: "\"\(name)\": \"o\"", with: "\"\(name)\": \"p\"")
        }
        // The parent has 100,000 rows.
        let part = Self.part(answer.plan, Self.lookup, MySQLPlanWorkload.objects, driver: .mysql, rows: 1_000_000)
        #expect(part == .readsParent)
    }

    @Test(arguments: PostgresPlanFixture.servers)
    func aParentReadForEachRowIsReadTooOftenOnPostgres(server: String) throws {
        let document = try PostgresPlanFixture("subquery-in-output", server).estimated
            .replacingOccurrences(of: #""Alias": "p""#, with: #""Alias": "c""#)
            .replacingOccurrences(of: #""Alias": "o""#, with: #""Alias": "p""#)
        #expect(Self.part(PostgresPlanFixture.raw(document), "", driver: .postgres, rows: 1_000_000) == .readsParent)
    }

    /// SQL Server tells the rows that are read apart from those that are left.
    @Test func theRowsReadOfAParentCountOnSQLServer() throws {
        let document = try #require(try SQLServerPlanFixture.all.get().answers["scan-filter"]).document
            .replacingOccurrences(of: #"Table="[orders]""#, with: #"Table="[orders]" Alias="[p]""#)
        #expect(Self.part(SQLServerPlanFixture.raw(document), Self.scan, driver: .sqlserver, rows: 10_000) == .readsParent)
        #expect(Self.part(SQLServerPlanFixture.raw(document), Self.scan, driver: .sqlserver, rows: 200_000) == .notShown)
    }

    @Test(arguments: [
        ("SEARCH c USING INTEGER PRIMARY KEY (rowid>? AND rowid<?)", PartPlan.seeks),
        ("SCAN c", PartPlan.readsTable),
        ("SCAN c USING INDEX orders_status", PartPlan.readsTable),
        ("SEARCH c USING INTEGER PRIMARY KEY (rowid>?)\nCORRELATED SCALAR SUBQUERY 1\n  SEARCH p USING INTEGER PRIMARY KEY (rowid=?)", PartPlan.seeks),
        ("SEARCH c USING INTEGER PRIMARY KEY (rowid>?)\nCORRELATED SCALAR SUBQUERY 1\n  SCAN p", PartPlan.readsParent),
        ("SEARCH c USING PRIMARY KEY (a>?)\nUSE TEMP B-TREE FOR ORDER BY", PartPlan.readsTable),
        ("SCAN c\nCORRELATED SCALAR SUBQUERY 1\n  SCAN p\nUSE TEMP B-TREE FOR ORDER BY", PartPlan.readsParent),
        (
            "SEARCH c USING PRIMARY KEY (a>?)\nCORRELATED SCALAR SUBQUERY 1\n  SEARCH p USING INTEGER PRIMARY KEY (rowid=?)\n  USE TEMP B-TREE FOR ORDER BY",
            PartPlan.seeks
        ),
    ])
    func onSQLite(lines: String, expected: PartPlan) {
        let sql = """
            SELECT COUNT(*), COUNT(CASE WHEN NOT EXISTS (SELECT 1 FROM customers AS p WHERE p.id = c.customer_id) THEN 1 END)
            FROM orders AS c WHERE c.rowid > ?1 AND c.rowid <= ?2
            """
        #expect(Self.part(SQLitePlan.raw(lines), sql, SQLitePlan.objects, driver: .sqlite) == expected)
    }

    /// The first rows are found, and then all after them are put in order. The
    /// plans are recorded ones of the whole table, with a search in place of
    /// the scan.
    @Test func aSortOfTheRestOfTheTableIsNoSearch() throws {
        let sql = "SELECT * FROM orders AS c ORDER BY note LIMIT 10"
        func expect(_ raw: RawPlan, _ objects: [SchemaObject] = [], driver: DriverID, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(Self.part(raw, sql, objects, driver: driver, rows: 10_000) == .readsTable, sourceLocation: sourceLocation)
            // A part that is sorted by itself.
            #expect(Self.part(raw, sql, objects, driver: driver, rows: 200_000) == .seeks, sourceLocation: sourceLocation)
        }
        for server in ["mysql84", "mariadb118"] {
            var answer = try #require(try MySQLPlanFixture.all[server]?.get().answers["sort-limit"])
            answer.text = answer.text.replacingOccurrences(of: #""table_name": "orders""#, with: #""table_name": "c""#)
                .replacingOccurrences(of: #""access_type": "ALL""#, with: #""access_type": "range""#)
            expect(answer.plan, MySQLPlanWorkload.objects, driver: .mysql)
        }
        let document = try #require(try SQLServerPlanFixture.all.get().answers["sort-top"]).document
            .replacingOccurrences(of: #"Table="[orders]""#, with: #"Table="[orders]" Alias="[c]""#)
            .replacingOccurrences(of: #""Clustered Index Scan""#, with: #""Clustered Index Seek""#)
        expect(SQLServerPlanFixture.raw(document), driver: .sqlserver)
        let sorted = try PostgresPlanFixture("large-sort", "postgres16").estimated
            .replacingOccurrences(of: #""Alias": "orders""#, with: #""Alias": "c""#)
            .replacingOccurrences(of: #""Seq Scan""#, with: #""Tid Range Scan""#)
        expect(PostgresPlanFixture.raw(sorted), driver: .postgres)
    }

    @Test func theWorstPlanOfAPartCounts() throws {
        let sql = "SELECT c.a, c.b FROM orders AS c WHERE (c.a, c.b) > (?1, ?2) ORDER BY c.a, c.b LIMIT 1 OFFSET 9999"
        func graph(_ lines: String) throws -> PlanGraph {
            let reading = PlanReader.read(SQLitePlan.raw(lines), statement: sql, objects: SQLitePlan.objects, driver: .sqlite)
            guard case .plan(let graph, _)? = reading else { throw CocoaError(.fileReadCorruptFile) }
            return graph
        }
        let found = try graph("SEARCH c USING PRIMARY KEY (a>?)")
        let sorted = try graph("SEARCH c USING PRIMARY KEY (a>?)\nUSE TEMP B-TREE FOR LAST TERM OF ORDER BY")
        #expect(PartPlan(of: [found, found], rows: 10_000) == .seeks)
        #expect(PartPlan(of: [found, sorted], rows: 10_000) == .readsTable)
        let parent = try graph("SEARCH c USING PRIMARY KEY (a>?)\nCORRELATED SCALAR SUBQUERY 1\n  SCAN p")
        #expect(PartPlan(of: [sorted, parent], rows: 10_000) == .readsParent)
        #expect(PartPlan(of: [found, nil], rows: 10_000) == .notShown)
        #expect(PartPlan(of: [], rows: 10_000) == .notShown)
    }

    @Test func aPlanThatIsMissingSaysNothing() {
        #expect(PartPlan(nil, rows: 10_000) == .notShown)
        #expect(PartPlan(PlanGraph(kind: .estimated, steps: []), rows: 10_000) == .notShown)
    }
}
