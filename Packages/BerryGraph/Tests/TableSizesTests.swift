import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Where the space is")
struct TableSizesTests {
    private static let now = Date(timeIntervalSince1970: 1_796_083_200)
    private static let start = now - 400 * 86_400
    /// Of a table of PostgreSQL on a server that counts and is no standby.
    private static let ordinary = SchemaTableHealth(deadRows: 0, transactionAge: 50)

    private static func ago(_ days: Int) -> Date { now - TimeInterval(days) * 86_400 }

    private static func key(_ name: String, kind: String = "table") -> SchemaObjectKey {
        SchemaObjectKey(database: "shop", name: name, kind: kind)
    }

    /// The last numbers of a table and those of an earlier day.
    private struct Numbers {
        let name: String
        var bytes: Int64?
        var before: Int64?
        var days = 30
        var reads: Int64? = 0
        var since = TableSizesTests.start, sinceBefore = TableSizesTests.start
        var health: SchemaTableHealth? = TableSizesTests.ordinary

        var record: SchemaStatsRecord {
            SchemaStatsRecord(
                profileID: UUID(), database: "shop", name: name, sizeBytes: bytes, seqScan: reads, idxScan: reads,
                updatedAt: TableSizesTests.now, countsSince: since, health: health
            )
        }

        var span: SchemaStatsSpan {
            SchemaStatsSpan(
                database: "shop", name: name,
                last: SchemaStatsDay(
                    day: 2, readAt: TableSizesTests.now, sizeBytes: bytes, seqScan: reads, idxScan: reads, countsSince: since
                ),
                before: SchemaStatsDay(
                    day: 1, readAt: TableSizesTests.ago(days), sizeBytes: before, seqScan: 0, idxScan: 0, countsSince: sinceBefore
                )
            )
        }
    }

    private static func sizes(_ numbers: [Numbers], objects: [SchemaObjectKey] = []) -> TableSizes {
        TableSizes(numbers.map(\.span), statistics: numbers.map(\.record), objects: objects, now: now)
    }

    @Test func largestComeFirstAndMissingSizesAreCounted() {
        let numbers = (1...12).map { Numbers(name: "t\($0)", bytes: Int64($0) * 1_000) } + [Numbers(name: "none")]
        let sizes = Self.sizes(numbers, objects: [Self.key("t12", kind: "view")])
        #expect(sizes.total == 78_000 && sizes.withoutSize == 1 && sizes.largest.count == 10)
        #expect(sizes.largest.first?.table == Self.key("t12", kind: "view") && sizes.largest.last?.table == Self.key("t3"))
        // Nothing is known of an earlier size.
        #expect(sizes.largest.allSatisfy { $0.before == nil } && sizes.grown.isEmpty && !sizes.isGrowthKnown)
    }

    @Test func tableThatShrankHasNotGrown() {
        let sizes = Self.sizes([
            Numbers(name: "shrank", bytes: 100_000_000, before: 900_000_000), Numbers(name: "same", bytes: 5, before: 5),
            Numbers(name: "small", bytes: TableSizes.leastGrowth - 1, before: 0), Numbers(name: "slow", bytes: 1_099_000_000, before: 1_000_000_000),
            Numbers(name: "new", bytes: TableSizes.leastGrowth, before: 0), Numbers(name: "grown", bytes: 1_100_000_000, before: 1_000_000_000),
        ])
        #expect(sizes.grown.map(\.table.name) == ["grown", "new"] && sizes.grown.first?.before?.sizeBytes == 1_000_000_000)
        #expect(sizes.isGrowthKnown && sizes.withoutEarlierSize == 0)
    }

    @Test func tablesMadeSinceAreCounted() {
        let sizes = Self.sizes([
            Numbers(name: "old", bytes: 5, before: 5), Numbers(name: "made", bytes: 900_000_000), Numbers(name: "young", bytes: 5, before: 5, days: 6),
            Numbers(name: "none"),
        ])
        #expect(sizes.isGrowthKnown && sizes.withoutEarlierSize == 2)
    }

    /// The largest tables alone can be in one.
    @Test func schemasAreThoseOfAllTables() {
        let one = Numbers(name: "orders", bytes: 5), two = SchemaStatsRecord(profileID: UUID(), database: "archive", name: "orders", updatedAt: Self.now)
        #expect(!Self.sizes([one]).hasSeveralSchemas)
        #expect(TableSizes([], statistics: [one.record, two], now: Self.now).hasSeveralSchemas)
    }

    /// The view before version 14, which has the partitions alone.
    @Test func partitionsWithoutTheirTableCountByThemselves() {
        let numbers = [Numbers(name: "events_2025", bytes: 900), Numbers(name: "orders", bytes: 5)]
        let objects = [Self.key("orders"), Self.key("events")]
        func sizes(_ numbers: [Numbers], partitioned: Set<SchemaObjectKey>) -> TableSizes {
            TableSizes(numbers.map(\.span), statistics: numbers.map(\.record), objects: objects, partitioned: partitioned, now: Self.now)
        }
        let alone = sizes(numbers, partitioned: [Self.key("events")])
        #expect(alone.hasPartitionsAlone && alone.withoutSize == 0 && alone.total == 905)
        // A plain table that was made since, and a divided one.
        let made = [sizes(numbers, partitioned: []), sizes([numbers[1]], partitioned: [Self.key("events")])]
        #expect(made.map(\.hasPartitionsAlone) == [false, false] && made.map(\.withoutSize) == [1, 1])
    }

    /// The checks need its record, and the list of what nothing reads has it.
    @Test func aPartitionCountsWithItsTable() {
        var part = Numbers(name: "events_2025", bytes: 900_000_000, before: 1), deeper = Numbers(name: "events_2026")
        part.health?.isPartition = true
        deeper.health = SchemaTableHealth(isPartition: true)
        let events = Numbers(name: "events", bytes: 900_000_000, before: 1, health: SchemaTableHealth())
        let numbers = [events, part, deeper]
        let sizes = TableSizes(
            numbers.map(\.span), statistics: numbers.map(\.record), objects: [Self.key("events")], partitioned: [Self.key("events")], now: Self.now
        )
        #expect(sizes.total == 900_000_000 && sizes.withoutSize == 0 && !sizes.hasPartitionsAlone)
        #expect(sizes.largest.map(\.table.name) == ["events"] && sizes.grown.map(\.table.name) == ["events"])
        #expect(sizes.unread.map(\.table.name) == ["events_2025"] && sizes.notInSchema == [Self.key("events_2025")])
    }

    /// A partition of PostgreSQL has numbers, and the schema does not list it.
    @Test func whatTheSchemaDoesNotListIsSaid() {
        let numbers = [
            Numbers(name: "events_2025", bytes: 900_000_000, before: 1), Numbers(name: "orders", bytes: 5), Numbers(name: "events"),
        ]
        let sizes = Self.sizes(numbers, objects: [Self.key("orders"), Self.key("events")])
        #expect(sizes.notInSchema == [Self.key("events_2025")])
        #expect(sizes.largest.map(\.table.name) == ["events_2025", "orders"] && sizes.withoutSize == 1)
    }

    /// One was made since, and one was being changed by another session.
    @Test func aTableThatTheReadingLeftOutHasNoKnownSize() {
        let sizes = Self.sizes([Numbers(name: "orders", bytes: 5)], objects: ["orders", "added"].map { Self.key($0) } + [Self.key("open", kind: "view")])
        #expect(sizes.withoutSize == 1 && sizes.total == 5)
    }

    @Test func withoutAnySizeThereIsNoList() {
        let sizes = Self.sizes([Numbers(name: "a", before: 5), Numbers(name: "b")])
        #expect(sizes.total == 0 && sizes.withoutSize == 2 && sizes.largest.isEmpty && sizes.grown.isEmpty && !sizes.isGrowthKnown)
    }

    /// The day keeps the counters of its morning when they are refused later.
    @Test func growthNeedsTheSizesAlone() {
        let orders = Numbers(name: "orders", bytes: 900_000_000, before: 1, reads: 7)
        var refused = orders.record
        (refused.seqScan, refused.idxScan, refused.countsSince) = (nil, nil, nil)
        let sizes = TableSizes([orders.span], statistics: [refused], now: Self.now)
        #expect(sizes.grown.map(\.table.name) == ["orders"] && sizes.isGrowthKnown)
        #expect(sizes.unread.isEmpty && sizes.unknownReads == 1)
    }

    /// The day of the last reading is without a size then.
    @Test func aSizeOfAnEarlierReadingKeepsItsTime() {
        func sizes(readBefore days: Int, on last: SchemaStatsDay) -> TableSizes {
            var orders = Numbers(name: "orders", bytes: 900_000_000, before: 1)
            orders.health = SchemaTableHealth(sizeReadAt: Int64(Self.ago(days).timeIntervalSince1970))
            let span = SchemaStatsSpan(database: "shop", name: "orders", last: last, before: orders.span.before)
            return TableSizes([span], statistics: [orders.record], now: Self.now)
        }
        let empty = SchemaStatsDay(day: 2, readAt: Self.now)
        let kept = sizes(readBefore: 2, on: empty)
        #expect(kept.total == 900_000_000 && kept.readAt == Self.ago(2) && kept.grown.map(\.table.name) == ["orders"])
        // The first size is of 30 days ago, which is less than a week earlier.
        #expect(!sizes(readBefore: 25, on: empty).isGrowthKnown)
        // A day with another size is not of the server that was read.
        #expect(!sizes(readBefore: 2, on: SchemaStatsDay(day: 2, readAt: Self.now, sizeBytes: 5)).isGrowthKnown)
        #expect(Self.sizes([Numbers(name: "orders", bytes: 5)]).readAt == nil)
    }

    @Test func growthOfADayIsNotSaid() {
        let sizes = Self.sizes([Numbers(name: "a", bytes: 900_000_000, before: 1, days: 6)])
        #expect(sizes.grown.isEmpty && !sizes.isGrowthKnown)
    }

    /// The span of a table that is gone, and one that is not of this reading.
    @Test func onlyTheTablesOfTheLastReadingCount() {
        let gone = Numbers(name: "gone", bytes: 900_000_000, before: 1), orders = Numbers(name: "orders", bytes: 900_000_000, before: 1)
        var elsewhere = orders
        elsewhere.bytes = 5
        let sizes = TableSizes([gone.span, elsewhere.span], statistics: [orders.record], now: Self.now)
        #expect(sizes.largest.map(\.table.name) == ["orders"] && sizes.total == 900_000_000)
        #expect(sizes.grown.isEmpty && sizes.unread.isEmpty && sizes.unknownReads == 1)
    }

    @Test func tableOfTwoCountingPeriodsIsNotUnread() {
        let sizes = Self.sizes([
            Numbers(name: "unread"), Numbers(name: "reset", since: Self.ago(3)), Numbers(name: "short", days: 29),
            // A standby, and a partitioned table, whose partitions are read.
            Numbers(name: "standby", health: SchemaTableHealth(transactionAge: 50)), Numbers(name: "parted", health: SchemaTableHealth()),
            Numbers(name: "of_an_earlier_version", health: nil), Numbers(name: "read", reads: 7),
        ])
        #expect(sizes.unread == [TableSizes.Unread(table: Self.key("unread"), countsSince: Self.start)])
        // Without the date of a read it can be a year ago.
        #expect(sizes.unknownReads == 6)
    }

    @Test func lastReadIsNamedWhereTheServerKeepsIt() {
        func seconds(_ days: Int) -> Int64 { Int64(Self.ago(days).timeIntervalSince1970) }
        let sizes = Self.sizes([
            Numbers(name: "old", reads: 7, health: SchemaTableHealth(deadRows: 0, transactionAge: 50, lastRead: seconds(365))),
            Numbers(name: "fresh", reads: 7, health: SchemaTableHealth(deadRows: 0, transactionAge: 50, lastRead: seconds(29))),
            Numbers(name: "standby", reads: 7, health: SchemaTableHealth(transactionAge: 50, lastRead: seconds(365))),
            // SQL Server has no transaction IDs.
            Numbers(name: "other", reads: 7, health: SchemaTableHealth(lastRead: seconds(30))),
        ])
        #expect(sizes.unread == [
            TableSizes.Unread(table: Self.key("old"), lastReadAt: Self.ago(365)),
            TableSizes.Unread(table: Self.key("other"), lastReadAt: Self.ago(30)),
        ])
        #expect(sizes.unknownReads == 1)
    }
}
