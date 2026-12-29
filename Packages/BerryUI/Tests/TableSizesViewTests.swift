import BerryDriverKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Sizes for tests and pictures of the end of the list of findings.
enum TableSizesSamples {
    static func ago(_ days: Int) -> Date { FoundThings.day - TimeInterval(days) * 86_400 }

    /// The numbers of a table now, and its size on an earlier day.
    struct Numbers {
        let name: String
        var schema = "shop"
        var bytes: Int64?
        var before: Int64?
        var days = 30
        var isRead = true
        var isListed = true
        /// Whether the schema has it as a partitioned table, and whether its
        /// size counts with that of one.
        var isPartitioned = false, isPartition = false
    }

    static func sizes(_ tables: [Numbers]) -> TableSizes {
        let since = ago(400)
        let records = tables.map { table in
            SchemaStatsRecord(
                profileID: UUID(), database: table.schema, name: table.name, sizeBytes: table.bytes, seqScan: table.isRead ? 7 : 0, idxScan: 0,
                updatedAt: FoundThings.day, countsSince: since,
                health: SchemaTableHealth(
                    deadRows: 0, transactionAge: 50, lastRead: table.isRead ? Int64(FoundThings.day.timeIntervalSince1970) : nil,
                    isPartition: table.isPartition ? true : nil
                )
            )
        }
        let spans = zip(tables, records).map { table, record in
            SchemaStatsSpan(
                database: table.schema, name: table.name,
                last: SchemaStatsDay(
                    day: 2, readAt: FoundThings.day, sizeBytes: record.sizeBytes, seqScan: record.seqScan, idxScan: record.idxScan,
                    countsSince: since
                ),
                before: SchemaStatsDay(day: 1, readAt: ago(table.days), sizeBytes: table.before, seqScan: 0, idxScan: 0, countsSince: since)
            )
        }
        let listed = tables.filter { $0.isListed }.map { FoundThings.table($0.name, in: $0.schema) }
        let partitioned = Set(tables.filter { $0.isPartitioned }.map { FoundThings.table($0.name, in: $0.schema) })
        return TableSizes(spans, statistics: records, objects: listed, partitioned: partitioned, now: FoundThings.day)
    }

    static func report(
        _ sizes: TableSizes?, on engine: SchemaSnapshot.Engine = .postgres, seesEverything: Bool? = nil, schemas: [String]? = nil
    ) -> FindingsReport {
        FindingsReport(
            items: [], ran: FoundThings.checks, sizes: sizes, schemaReadAt: FoundThings.day,
            statisticsReadAt: sizes == nil ? nil : FoundThings.day, engine: engine, seesEverything: seesEverything, schemas: schemas
        )
    }
}

@MainActor
@Suite("Where the space is, on the screen")
struct TableSizesViewTests {
    private typealias Numbers = TableSizesSamples.Numbers

    private static let giga: Int64 = 1_073_741_824

    private func growth(_ sizes: TableSizes, on driver: DriverID) throws -> String? {
        let row = try #require(sizes.grown.first)
        return TableSizesText.growth(
            of: row, readAt: FoundThings.day, on: driver, now: FoundThings.day, locale: Locale(identifier: "en_GB")
        )
    }

    // MARK: Growth

    @Test func firstWeekShowsNoGrowth() {
        let sizes = TableSizesSamples.sizes([Numbers(name: "orders", bytes: 2 * Self.giga, before: 1, days: 6)])
        #expect(sizes.grown.isEmpty)
        #expect(TableSizesText.noGrowth(sizes) == "No size from at least a week earlier is known yet.")
        // After that an empty list says something about the tables.
        let known = TableSizesSamples.sizes([Numbers(name: "orders", bytes: Self.giga, before: Self.giga, days: 7)])
        #expect(TableSizesText.noGrowth(known)
            == "No table with readings a week apart grew by \(0.1.formatted(.percent)) and \(ObjectText.bytes(TableSizes.leastGrowth)) or more.")
        #expect(ObjectText.bytes(TableSizes.leastGrowth).hasPrefix("16"))
    }

    @Test func tablesWithoutAnEarlierSizeAreCounted() {
        let known = Numbers(name: "old", bytes: 1, before: 1)
        func words(_ tables: Numbers...) -> String? { TableSizesText.withoutEarlierSize(TableSizesSamples.sizes(tables)) }
        #expect(words(known) == nil && words(known, Numbers(name: "a", bytes: 1)) == "1 table has no size from a week earlier.")
        #expect(words(known, Numbers(name: "a", bytes: 1), Numbers(name: "b", bytes: 1)) == "2 tables have no size from a week earlier.")
        // The empty list says it.
        #expect(words(Numbers(name: "a", bytes: 1)) == nil)
    }

    @Test func growthNamesTheDayItIsComparedWith() throws {
        let sizes = TableSizesSamples.sizes([Numbers(name: "orders", bytes: 3 * Self.giga, before: Self.giga)])
        let day = TableSizesSamples.ago(30).formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: "en_GB"))
        )
        let more = ObjectText.bytes(2 * Self.giga)
        #expect(try growth(sizes, on: .postgres) == "\(more) larger since \(day)")
        #expect(try growth(sizes, on: .mysql) == "About \(more) larger since \(day)")
    }

    // MARK: Sizes

    @Test func tablesWithoutASizeAreCounted() {
        let some = TableSizesSamples.sizes([Numbers(name: "a", bytes: 1), Numbers(name: "b"), Numbers(name: "c")])
        #expect(TableSizesText.withoutSize(some) == "The size of 2 tables is not known.")
        let one = TableSizesSamples.sizes([Numbers(name: "a", bytes: 1), Numbers(name: "b")])
        #expect(TableSizesText.withoutSize(one) == "The size of 1 table is not known.")
        #expect(TableSizesText.withoutSize(TableSizesSamples.sizes([Numbers(name: "a", bytes: 1)])) == nil)
    }

    /// Before version 14 a partitioned table has no numbers.
    @Test func partitionsAreExplainedWhereTheyCountAlone() {
        let alone = TableSizesSamples.sizes([
            Numbers(name: "events", isPartitioned: true), Numbers(name: "events_2026", bytes: 1, isListed: false),
        ])
        #expect(TableSizesText.partitions(alone) != nil && TableSizesText.withoutSize(alone) == nil)
        let whole = TableSizesSamples.sizes([
            Numbers(name: "events", bytes: 1, isPartitioned: true), Numbers(name: "events_2026", bytes: 1, isListed: false, isPartition: true),
        ])
        #expect(TableSizesText.partitions(whole) == nil && whole.total == 1)
        #expect(TableSizesText.partitions(TableSizesSamples.sizes([Numbers(name: "a", bytes: 1)])) == nil)
    }

    @Test func theTotalIsOfAllTablesOnlyWhenNoneWasLeftOut() {
        let sizes = TableSizesSamples.sizes([Numbers(name: "a", bytes: Self.giga), Numbers(name: "b", bytes: Self.giga)])
        let sum = ObjectText.bytes(2 * Self.giga)
        func total(_ sizes: TableSizes, seesEverything: Bool? = nil, schemas: [String]? = nil) -> String {
            let report = TableSizesSamples.report(sizes, seesEverything: seesEverything, schemas: schemas)
            return TableSizesText.total(sizes, in: report, on: .postgres)
        }
        #expect(total(sizes) == "All tables: \(sum)" && total(sizes, seesEverything: true) == "All tables: \(sum)")
        #expect(total(sizes, seesEverything: false) == "Tables with a known size: \(sum)")
        #expect(total(sizes, schemas: ["shop"]) == "Tables with a known size: \(sum)")
        let some = TableSizesSamples.sizes([Numbers(name: "a", bytes: 2 * Self.giga), Numbers(name: "b")])
        #expect(total(some) == "Tables with a known size: \(sum)")
    }

    @Test func sizesOfAnEarlierReadingSaySo() {
        let day = TableSizesSamples.ago(3)
        let record = SchemaStatsRecord(
            profileID: UUID(), database: "shop", name: "a", sizeBytes: 1, updatedAt: FoundThings.day,
            health: SchemaTableHealth(sizeReadAt: Int64(day.timeIntervalSince1970))
        )
        #expect(TableSizesText.earlier(TableSizes([], statistics: [record], now: FoundThings.day))
            == "The last reading gave no sizes. These are from \(AnnotationScreenText.date(day)).")
        #expect(TableSizesText.earlier(TableSizesSamples.sizes([Numbers(name: "a", bytes: 1)])) == nil)
    }

    @Test func anEstimateSaysThatItIsOne() {
        let sizes = TableSizesSamples.sizes([Numbers(name: "a", bytes: Self.giga)]), size = ObjectText.bytes(Self.giga)
        #expect(TableSizesText.total(sizes, in: TableSizesSamples.report(sizes, on: .mysql), on: .mysql) == "All tables: about \(size)")
        #expect(TableSizesText.size(Self.giga, on: .mysql) == "about \(size)" && TableSizesText.note(on: .mysql) == "Estimate, with their indexes")
        let kept = TableSizesText.evidence(readAt: FoundThings.day, on: .mysql)
        #expect(kept == Evidence(count: .estimate, source: .storedSize(.notGiven), readAt: FoundThings.day, isKeptForADay: true))
        #expect(EvidenceText.summary(of: kept) == "This is an estimate. The real size can be higher or lower.")
        // MariaDB keeps no number for a day.
        #expect(!TableSizesText.evidence(readAt: nil, on: .mariadb).isKeptForADay)
        for engine in [SchemaSnapshot.Engine.postgres, .sqlserver] {
            #expect(TableSizesText.evidence(readAt: nil, on: engine) == Evidence(count: .exact, source: .storedSize(nil)))
        }
        #expect(TableSizesText.size(Self.giga, on: .sqlserver) == size && TableSizesText.note(on: .sqlserver) == "Measured, with their indexes")
    }

    @Test func sqliteSaysWhyThereIsNone() {
        #expect(TableSizesText.missing(on: .sqlite) == "SQLite does not keep the size of a table. Reading it would read the whole file.")
        #expect(TableSizesText.missing(on: .postgres) == nil && TableSizesText.missing(on: nil) == nil)
    }

    // MARK: Reads

    @Test func unreadTablesMentionBackups() {
        #expect(TableSizesText.aboutUnread(on: .postgres).contains("pg_dump"))
        // Its counters are about queries, and it has no such program.
        #expect(!TableSizesText.aboutUnread(on: .sqlserver).contains("pg_dump"))
        let sizes = TableSizesSamples.sizes([Numbers(name: "old_logs", bytes: 1, isRead: false), Numbers(name: "orders", bytes: 1)])
        #expect(sizes.unread.map(\.table.name) == ["old_logs"])
        #expect(TableSizesText.unread(sizes.unread.count) == "Tables without a counted read for 30 days or more: 1")
    }

    @Test func whetherATableWasReadIsNotGuessed() {
        let read = TableSizes.Unread(table: FoundThings.table("a"), lastReadAt: FoundThings.day)
        #expect(TableSizesText.lastRead(read)?.hasPrefix("Last counted read: ") == true)
        let never = TableSizes.Unread(table: FoundThings.table("a"), countsSince: FoundThings.day)
        #expect(TableSizesText.lastRead(never) == "No read counted since \(AnnotationScreenText.date(FoundThings.day))")
        let unknown = TableSizesSamples.sizes([Numbers(name: "a", bytes: 1, days: 3, isRead: false)])
        #expect(unknown.unread.isEmpty)
        #expect(TableSizesText.unknownReads(unknown, on: .postgres) == "For 1 table it is not known whether it was read lately.")
        #expect(TableSizesText.unknownReads(unknown, on: .mysql) == "This server does not say when a table was last read.")
        #expect(TableSizesText.unknownReads(TableSizesSamples.sizes([Numbers(name: "a", bytes: 1)]), on: .postgres) == nil)
    }

    // MARK: Keys

    /// 25 tables that nothing reads, of which 10 are listed by their size, and
    /// a larger one that the schema does not have.
    private func loaded() async -> (model: FindingsModel, report: FindingsReport) {
        let tables = (1...25).map {
            Numbers(name: String(format: "t%02d", $0), bytes: Int64($0) * Self.giga, before: Self.giga, isRead: false)
        } + [Numbers(name: "other", bytes: 99 * Self.giga, isListed: false)]
        let report = TableSizesSamples.report(TableSizesSamples.sizes(tables)), model = FindingsModel()
        await model.load { _ in report }
        return (model, report)
    }

    @Test func aTableOfTheListIsSelectedAndOpened() async {
        let (model, report) = await loaded()
        let largest = FoundThings.table("t25"), other = FindingsModel.RowID.sized(FoundThings.table("other"))
        #expect(model.sized(in: report).map(\.table.name).prefix(2) == ["other", "t25"])
        #expect(model.table(of: .sized(largest)) == largest && model.table(of: .unread(largest)) == largest)
        #expect(model.table(of: other) == nil && !model.use(other))

        // It is not among those that grew, and a search hides them all.
        model.selection = other
        model.showsGrown = true
        #expect(model.selection == nil)
        model.selection = .sized(largest)
        model.showsGrown = false
        #expect(model.selection == .sized(largest))
        model.search = "t25"
        #expect(model.selection == nil)
    }

    @Test func theTablesThatNothingReadsOpenLikeAnyOtherLine() async {
        let (model, report) = await loaded()
        func unread(_ name: String) -> FindingsModel.RowID { .unread(FoundThings.table(name)) }
        #expect(model.unread(in: report).isEmpty && model.heading(of: unread("t01")) == .unreadTables)
        model.click(.unreadTables)
        #expect(model.selection == .unreadTables && model.unread(in: report).count == FindingsModel.firstRows)
        // The keyboard goes on where the row was.
        #expect(model.use(.allUnread))
        #expect(model.unread(in: report).count == 25 && model.selection == unread("t21"))
        model.setOpen(.unreadTables, false)
        #expect(model.selection == nil)
    }

    // MARK: Room

    @Test func aLongNameTakesMoreLinesAndNotMoreWidth() {
        let row = TableSizeRow(
            table: FoundThings.table(FoundThings.longName), namesSchema: true, size: "1,023.99 GB", note: "About 1,023.99 GB larger since 3 Dec 2026",
            onReveal: {}
        )
        let host = NSHostingController(rootView: row)
        let narrow = host.sizeThatFits(in: CGSize(width: 280, height: 10_000)), wide = host.sizeThatFits(in: CGSize(width: 900, height: 10_000))
        #expect(narrow.width <= 280, "\(narrow)")
        #expect(narrow.height > wide.height, "\(narrow) \(wide)")
    }
}

/// The section alone, for a person to look at.
@MainActor
@Suite("Table sizes pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct TableSizesPictures {
    private typealias Numbers = TableSizesSamples.Numbers

    private func write(_ name: String, _ report: FindingsReport) async throws {
        for (suffix, width) in [("", 900.0), ("-narrow", 320)] {
            try await ViewSnapshot.write(
                "table-sizes-\(name)\(suffix)", size: CGSize(width: width, height: 620),
                List { TableSizesSection(report: report, model: FindingsModel(), onReveal: { _ in }) }.listStyle(.inset)
            )
        }
    }

    @Test func sections() async throws {
        let mega: Int64 = 1_048_576
        let tables: [Numbers] = (1...12).map { Numbers(name: "table_\($0)", bytes: Int64($0) * 700 * mega, before: 600 * mega) } + [
            Numbers(name: "events", isPartitioned: true), Numbers(name: "events_2026", bytes: 9_000 * mega, isListed: false),
            Numbers(name: FoundThings.longName, schema: "archive", bytes: 20_000 * mega, isRead: false),
        ]
        let sizes = TableSizesSamples.sizes(tables)
        try await write("postgres", TableSizesSamples.report(sizes))
        try await write("mysql", TableSizesSamples.report(sizes, on: .mysql))
        try await write("sqlite", TableSizesSamples.report(nil, on: .sqlite))
    }
}
