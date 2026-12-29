import BerryDriverKit
import BerryStore
import Foundation

/// Where the space of a database is, how it has grown, and which tables nothing
/// reads. It is no finding and asks nothing.
public struct TableSizes: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public let table: SchemaObjectKey
        public let bytes: Int64
        /// An earlier day to compare with, see `SchemaStatsSpan.before`. Nil
        /// when there is none with a size.
        public let before: SchemaStatsDay?

        public init(table: SchemaObjectKey, bytes: Int64, before: SchemaStatsDay? = nil) {
            self.table = table
            self.bytes = bytes
            self.before = before
        }
    }

    /// A table that nothing read for at least `IndexUse.daysToWatch` days. A
    /// backup reads as well.
    public struct Unread: Sendable, Equatable {
        public let table: SchemaObjectKey
        /// Nil when no read was counted since the counters began.
        public let lastReadAt: Date?
        /// When the counters began, where `lastReadAt` is nil.
        public let countsSince: Date?

        public init(table: SchemaObjectKey, lastReadAt: Date? = nil, countsSince: Date? = nil) {
            self.table = table
            self.lastReadAt = lastReadAt
            self.countsSince = countsSince
        }
    }

    /// How much more a table takes at least when it is said to have grown. It
    /// is a tenth of what it had as well.
    public static let leastGrowth: Int64 = 16 * 1_048_576
    public static let leastShareOfGrowth = 0.1

    /// Of the tables with a size. A partition counts with its table.
    public let total: Int64
    /// When the sizes were read, where the last reading was refused them and
    /// they are of an earlier one. Nil when they are of the last.
    public let readAt: Date?
    /// How many have none, also because the last reading left them out.
    public let withoutSize: Int
    /// Whether the partitions of PostgreSQL count each by itself, because their
    /// tables have no numbers. That is so before version 14.
    public let hasPartitionsAlone: Bool
    /// Whether the tables are in more than one schema.
    public let hasSeveralSchemas: Bool
    /// At most 10 each. `grown` has those that took at least 10% and
    /// `leastGrowth` more than at the earlier day, the most first.
    public let largest, grown: [Row]
    /// Whether any table has two sizes that were read a week apart. Without
    /// them `grown` is empty because nobody knows.
    public let isGrowthKnown: Bool
    /// How many tables with a size have none that was read a week earlier, such
    /// as those made since.
    public let withoutEarlierSize: Int
    /// By name.
    public let unread: [Unread]
    /// Of how many tables nobody knows whether something read them lately.
    public let unknownReads: Int
    /// Those of the tables named here that the schema does not list, so that
    /// there is nothing to open: the partitions of PostgreSQL.
    public let notInSchema: Set<SchemaObjectKey>

    /// - Parameters:
    ///   - spans: of the place where the numbers were read. A table that is gone
    ///     still has one, and is left out.
    ///   - statistics: of the last reading.
    ///   - objects: the tables and views of the schema. The numbers do not tell
    ///     a materialized view from a table.
    ///   - partitioned: those of `objects` that PostgreSQL keeps in partitions.
    ///   - now: when the numbers are looked at.
    public init(
        _ spans: [SchemaStatsSpan], statistics: [SchemaStatsRecord], objects: [SchemaObjectKey] = [],
        partitioned: Set<SchemaObjectKey> = [], now: Date
    ) {
        let known = Dictionary(
            objects.map { (ObjectKey(database: $0.database, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let spanOfTable = Dictionary(
            spans.map { (ObjectKey(database: $0.database, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var read: Set<ObjectKey> = [], unsized: Set<SchemaObjectKey> = []
        var hasPartitions = false
        var rows: [Row] = [], grown: [(row: Row, by: Int64)] = [], unread: [Unread] = []
        var compared = 0, unknownReads = 0
        var readAt: Date?
        for record in statistics {
            let name = ObjectKey(database: record.database, name: record.name)
            read.insert(name)
            let table = known[name] ?? SchemaObjectKey(database: record.database, name: record.name, kind: Self.tableKind)
            let span = spanOfTable[name], health = record.health
            switch Self.reads(of: record, health, span.flatMap { $0.last.has(record) ? $0 : nil }, now: now) {
            case .notRead(let last):
                unread.append(Unread(table: table, lastReadAt: last, countsSince: last == nil ? record.countsSince : nil))
            case .read: break
            case .unknown: unknownReads += 1
            }
            if health?.isPartition == true {
                hasPartitions = true
                continue
            }
            guard let bytes = record.sizeBytes else {
                unsized.insert(table)
                continue
            }
            let earlier = health?.sizeReadAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            if let earlier { readAt = min(readAt ?? earlier, earlier) }
            // The day can have the counters of an earlier reading, when the
            // last one was refused them. It has no size where that is of an
            // earlier day.
            let sized = span.flatMap { $0.last.sizeBytes == bytes || (earlier != nil && $0.last.sizeBytes == nil) ? $0 : nil }
            let before = sized?.before.flatMap { $0.sizeBytes == nil ? nil : $0 }
            let row = Row(table: table, bytes: bytes, before: before)
            rows.append(row)
            guard let sized, let before, let old = before.sizeBytes,
                  (earlier ?? sized.last.readAt).timeIntervalSince(before.readAt) >= 7 * 86_400 else { continue }
            compared += 1
            let more = bytes - old
            if more >= Self.leastGrowth, Double(more) >= Self.leastShareOfGrowth * Double(old) { grown.append((row, more)) }
        }
        func precedes(_ one: SchemaObjectKey, _ other: SchemaObjectKey) -> Bool {
            (one.name, one.database ?? "") < (other.name, other.database ?? "")
        }
        total = rows.reduce(0) { $0 + $1.bytes }
        self.readAt = readAt
        unsized.formUnion(objects.filter { $0.kind == Self.tableKind && !read.contains(ObjectKey(database: $0.database, name: $0.name)) })
        // Without a table that no reading knows of yet, whose partitions are
        // not known either.
        hasPartitionsAlone = !hasPartitions && !unsized.isDisjoint(with: partitioned) && read.contains { known[$0] == nil }
        withoutSize = (hasPartitionsAlone ? unsized.subtracting(partitioned) : unsized).count
        largest = Array(rows.sorted { $0.bytes == $1.bytes ? precedes($0.table, $1.table) : $0.bytes > $1.bytes }.prefix(10))
        self.grown = grown.sorted { $0.by == $1.by ? precedes($0.row.table, $1.row.table) : $0.by > $1.by }.prefix(10).map { $0.row }
        isGrowthKnown = compared > 0
        withoutEarlierSize = rows.count - compared
        hasSeveralSchemas = Set(statistics.map(\.database)).count > 1
        self.unread = unread.sorted { precedes($0.table, $1.table) }
        self.unknownReads = unknownReads
        let named = largest.map(\.table) + self.grown.map(\.table) + self.unread.map(\.table)
        notInSchema = Set(named).subtracting(objects)
    }

    private static let tableKind = SchemaObjectKind.table.rawValue

    private enum Reads {
        /// With the time of the last one, where the server keeps it.
        case notRead(last: Date?)
        case read, unknown
    }

    private static func reads(
        of record: SchemaStatsRecord, _ health: SchemaTableHealth?, _ span: SchemaStatsSpan?, now: Date
    ) -> Reads {
        let wanted = TimeInterval(IndexUse.daysToWatch) * 86_400
        guard let health else { return .unknown }
        // Only PostgreSQL has transaction IDs. There no number of dead rows
        // means that the server is a standby, whose primary counts its own
        // reads, or does not count.
        let isCountedHere = health.transactionAge == nil || health.deadRows != nil
        if let last = health.lastRead.map({ Date(timeIntervalSince1970: TimeInterval($0)) }) {
            guard now.timeIntervalSince(last) >= wanted else { return .read }
            let isOnStandby = GraphReader.indexCounters(of: record).values.contains { $0.isOnStandby == true }
            return isCountedHere && !isOnStandby ? .notRead(last: last) : .unknown
        }
        // A partitioned table is not read itself, only its partitions are, and
        // has no dead rows either. A counter only goes up, so 0 at the end is 0
        // for the whole period.
        guard health.deadRows != nil, record.seqScan == 0, record.idxScan == 0, let span, let before = span.before,
              let since = span.last.countsSince, before.countsSince == since,
              span.last.readAt.timeIntervalSince(before.readAt) >= wanted
        else { return .unknown }
        return .notRead(last: nil)
    }
}
