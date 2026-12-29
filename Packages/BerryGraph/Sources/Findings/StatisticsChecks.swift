import BerryDriverKit
import BerryStore
import Foundation

/// The numbers of one table, with its indexes by name as they were watched.
struct TableStatistics {
    let record: SchemaStatsRecord
    let indexes: [String: IndexUse]
}

/// Indexes without a use that were not watched for long enough.
public struct IndexesWaiting: Sendable, Equatable {
    public let indexes: Int
    /// Of the one that was watched longest, which is how long there are
    /// readings. Nil when no reading was compared with another one.
    public let daysWatched: Int?

    public init(indexes: Int, daysWatched: Int? = nil) {
        self.indexes = indexes
        self.daysWatched = daysWatched
    }
}

/// What the checks that need numbers found.
struct StatisticsResult {
    /// Tables, each counted once.
    struct Extent: Equatable {
        /// All that a check can look at. Partitions, which hold the rows of
        /// their table, are among them only for the checks of the rows.
        var tables = 0
        /// Those that it could not look at, or not in full, also where the
        /// reading says why.
        var left = 0
    }

    let found: [Finding]
    /// Without what stands in `StatsReading.gaps`. A table is in more than one
    /// where there are several reasons.
    let gaps: [FindingGap]
    let waiting: IndexesWaiting?
    let extents: [Finding.Check.Known: Extent]
}

/// The checks that need numbers of the server. They ask no server.
///
/// What a reading of the numbers was refused stands in `StatsReading.gaps`, and
/// is not said here again.
enum StatisticsChecks {
    /// The findings in the order of the checks: keys by how much of their
    /// numbers is used, and all others by table and name.
    /// Throws `CancellationError` alone.
    ///
    /// - Parameters:
    ///   - statistics: of one reading, also of tables that are not in the
    ///     snapshot. Empty when there was none.
    ///   - readAt: when that was.
    static func run(
        on snapshot: SchemaSnapshot, _ statistics: [SchemaObjectKey: TableStatistics], readAt: Date, dialect: (any SQLDialect)?
    ) throws -> StatisticsResult {
        var checker = StatisticsChecker(snapshot, statistics, readAt: readAt, dialect: dialect)
        let known = Set(snapshot.objects.map(\.key))
        // The schema leaves out the partitions of a table, which hold its rows.
        var places: [(key: SchemaObjectKey, object: SchemaSnapshot.Object?)] = snapshot.objects.map { ($0.key, $0) }
        for key in statistics.keys where !known.contains(key) { places.append((key, nil)) }
        for (key, object) in places.sorted(by: { ($0.key.name, $0.key.database ?? "") < ($1.key.name, $1.key.database ?? "") }) {
            try Task.checkCancellation()
            if let object {
                checker.look(at: object)
            } else if let table = statistics[key] {
                checker.look(atTheRowsOf: key, table.record, table.record.health)
            }
        }
        return checker.result
    }

    /// The rule under which earlier versions dismissed an index without a use.
    static let formerIndexRule = "index.unused"

    static func formerIDs(ofIndex name: String, in schema: String?) -> [String] {
        Insight.ids(rule: formerIndexRule, about: name, in: schema)
    }
}

private struct StatisticsChecker {
    private let engine: SchemaSnapshot.Engine
    private let statistics: [SchemaObjectKey: TableStatistics]
    private let readAt: Date
    private let dialect: (any SQLDialect)?
    /// Those that this engine has the numbers for.
    private let checks: [Finding.Check.Known]
    /// Without one nothing is known of any index, and the reading may say why.
    private let isAnyIndexCounted: Bool
    private let names: NameRule
    /// The columns that foreign keys refer to, by table.
    private let referred: [String: [[String]]]

    private var keys: [(share: Double, finding: Finding)] = []
    private var oldRows: [Finding] = [], idle: [Finding] = [], upkeep: [Finding] = []
    private var gaps: [Finding.Check.Known: [(reason: Evidence.Reason, tables: Int)]] = [:]
    /// How many tables each check can look at, and those that it could not
    /// look at in full.
    private var tables: [Finding.Check.Known: Int] = [:], left: [Finding.Check.Known: Set<SchemaObjectKey>] = [:]
    private var isStandby = false
    /// Whether there is something to count, though no index has a number.
    private var isEveryIndexUncounted = false
    private var waiting: [IndexUse] = []

    init(
        _ snapshot: SchemaSnapshot, _ statistics: [SchemaObjectKey: TableStatistics], readAt: Date, dialect: (any SQLDialect)?
    ) {
        engine = snapshot.engine
        self.statistics = statistics
        self.readAt = readAt
        self.dialect = dialect
        checks = switch snapshot.engine {
        case .postgres: [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind]
        case .mysql, .mariadb, .sqlserver: [.keyNearLimit, .indexIdle]
        case .sqlite: []
        }
        isAnyIndexCounted = statistics.values.contains { !$0.indexes.isEmpty }
        // A name that is taken for another one only keeps an index out.
        let names = NameRule(engine: snapshot.engine, takesCasesForOne: true, takesTableCasesForOne: true)
        var referred: [String: [[String]]] = [:]
        for key in snapshot.objects.lazy.flatMap({ $0.rules?.foreignKeys ?? [] }) {
            guard let table = key.referencedTable else { continue }
            referred[names.folded([.object(key.referencedSchema), .object(table)]), default: []].append(key.referencedColumns)
        }
        self.names = names
        self.referred = referred
    }

    var result: StatisticsResult {
        let byShare = keys.sorted { one, other in
            guard one.share == other.share else { return one.share > other.share }
            return (one.finding.table.name, one.finding.place.column ?? "") < (other.finding.table.name, other.finding.place.column ?? "")
        }
        let gaps = Finding.Check.Known.allCases.filter(\.needsNumbers).flatMap { check -> [FindingGap] in
            guard checks.contains(check) else { return [FindingGap(check: .init(check), reason: .engineHasNone)] }
            if check == .indexIdle, isEveryIndexUncounted { return [FindingGap(check: .indexIdle, reason: .notGiven)] }
            let elsewhere = check == .indexIdle && isStandby ? [FindingGap(check: .indexIdle, reason: standbyReason)] : []
            return elsewhere + (self.gaps[check] ?? []).map { FindingGap(check: .init(check), reason: $0.reason, tables: $0.tables) }
        }
        let longest = waiting.map(\.timeWatched).max() ?? 0
        return StatisticsResult(
            found: byShare.map { $0.finding } + oldRows + idle + upkeep, gaps: gaps,
            waiting: waiting.isEmpty
                ? nil : IndexesWaiting(indexes: waiting.count, daysWatched: longest > 0 ? Int(longest / 86_400) : nil),
            extents: tables.reduce(into: [:]) { $0[$1.key] = .init(tables: $1.value, left: left[$1.key]?.count ?? 0) }
        )
    }

    /// The primary has the same indexes and counts their use itself.
    private var standbyReason: Evidence.Reason {
        switch engine {
        case .sqlserver: .serverDoesNotCount("Updateability = READ_ONLY")
        case .mysql, .mariadb: .serverDoesNotCount("read_only = ON")
        case .postgres, .sqlite: StatsHarvester.isAStandby
        }
    }

    private mutating func add(_ reason: Evidence.Reason, to check: Finding.Check.Known, of table: SchemaObjectKey) {
        left[check, default: []].insert(table)
        var known = gaps[check] ?? []
        if let place = known.firstIndex(where: { $0.reason == reason }) {
            known[place].tables += 1
        } else {
            known.append((reason, 1))
        }
        gaps[check] = known
    }

    mutating func look(at object: SchemaSnapshot.Object) {
        guard let table = statistics[object.key] else {
            // It can be newer than the reading. A view has no numbers, but
            // for a materialized one.
            if !statistics.isEmpty, object.key.kind == SchemaObjectKind.table.rawValue {
                for check in checks {
                    tables[check, default: 0] += 1
                    add(.notGiven, to: check, of: object.key)
                }
            }
            return
        }
        // Each reading of it decodes a text.
        let health = table.record.health
        if checks.contains(.keyNearLimit) {
            tables[.keyNearLimit, default: 0] += 1
            if health == nil { add(.notGiven, to: .keyNearLimit, of: object.key) }
            if let keys = health?.keys {
                look(at: keys, of: object.key)
            } else {
                // The reading says why it did not get them.
                left[.keyNearLimit, default: []].insert(object.key)
            }
        }
        look(atTheRowsOf: object.key, table.record, health)
        if checks.contains(.indexIdle) {
            tables[.indexIdle, default: 0] += 1
            look(atTheIndexesOf: object, table)
        }
    }

    mutating func look(atTheRowsOf table: SchemaObjectKey, _ record: SchemaStatsRecord, _ health: SchemaTableHealth?) {
        guard engine == .postgres else { return }
        for check in [Finding.Check.Known.oldTransactionIDs, .upkeepBehind] {
            tables[check, default: 0] += 1
            if health == nil { add(.notGiven, to: check, of: table) }
        }
        guard let health else { return }
        look(atTheAgeOf: table, health)
        look(atTheUpkeepOf: table, record, health)
    }

    // MARK: Keys

    private mutating func look(at keys: [SchemaKeyUse], of table: SchemaObjectKey) {
        var reasons: [Evidence.Reason] = []
        for use in keys {
            guard let detail = Finding.Detail.nearLimit(use), let share = use.share else {
                switch use.unknown {
                // None of its numbers is used.
                case .neverUsed?: break
                // https://www.postgresql.org/docs/current/view-pg-sequences.html
                case .noRight?: reasons.append(.missingRight("USAGE ON SEQUENCE"))
                case .onStandby?: reasons.append(StatsHarvester.isAStandby)
                case nil: reasons.append(.unknown)
                }
                continue
            }
            guard share >= 0.5 else { continue }
            // The number that MySQL and MariaDB give is of their statistics.
            // For how long MySQL keeps it, see `KeyCounters.autoIncrementUse`.
            let isEstimate = engine == .mysql || engine == .mariadb
            self.keys.append((share, Finding(
                place: SchemaAnnotation.Place(object: table, column: use.column), detail: detail,
                evidence: Evidence(
                    count: isEstimate ? .estimate : .exact, source: .catalog, readAt: readAt,
                    isKeptForADay: engine == .mysql && !use.isLookedUp
                ),
                mark: CatalogChecker.mark([use.type, use.limit.description])
            )))
        }
        // A table counts once for each reason.
        for (place, reason) in reasons.enumerated() where reasons.firstIndex(of: reason) == place {
            add(reason, to: .keyNearLimit, of: table)
        }
    }

    /// Autovacuum begins at 200 million by itself, and the server refuses new
    /// transactions about 3 million before 2.1 billion
    /// (https://www.postgresql.org/docs/current/routine-vacuuming.html#VACUUM-FOR-WRAPAROUND).
    private mutating func look(atTheAgeOf table: SchemaObjectKey, _ health: SchemaTableHealth) {
        guard let age = health.transactionAge, age >= 1_000_000_000 else { return }
        oldRows.append(Finding(
            place: SchemaAnnotation.Place(object: table), detail: .oldTransactionIDs(age: age),
            evidence: Evidence(count: .exact, source: .catalog, readAt: readAt)
        ))
    }

    // MARK: Indexes

    private mutating func look(atTheIndexesOf object: SchemaSnapshot.Object, _ table: TableStatistics) {
        // The partitions of a table count the use of their own indexes, so for
        // those of a partitioned table there is no number.
        //
        // Without the constraints and keys nobody knows which index they need.
        let needed = ["indexes", "constraints", "foreign_keys"]
        guard let rules = object.rules, object.unrecorded.union(rules.unknown ?? []).isDisjoint(with: needed) else {
            // One that has no number while others do may have no index either.
            if !table.indexes.isEmpty || !isAnyIndexCounted {
                let isAsked = object.rules?.isBeyondLooks != true
                add(isAsked ? .notGiven : .overLimit(TableLooks.most), to: .indexIdle, of: object.key)
            }
            return
        }
        var isWhole = true
        // One that is off or hidden has no use for that reason.
        for index in rules.indexes.sorted(by: { $0.name < $1.name })
        where index.isValid != false && IndexAdvisor.isSpare(index, in: rules) && !servesAnotherTable(index, of: object.key) {
            guard index.unknown == nil, isUseCounted(index), let use = table.indexes[index.name] else {
                isWhole = false
                continue
            }
            guard use.isCounted else { continue }
            if use.isOnStandby {
                isStandby = true
            } else if use.isIdle(at: readAt) {
                idle.append(finding(for: index, use, of: object.key))
            } else if use.hasNoScans {
                waiting.append(use)
            }
        }
        guard !isWhole else { return }
        // An answer of MySQL or MariaDB can be without a row for any index, and
        // then no table was checked.
        if !isAnyIndexCounted { isEveryIndexUncounted = true }
        add(.notGiven, to: .indexIdle, of: object.key)
    }

    /// Whether 0 is known to mean no use. That MySQL and MariaDB count the uses
    /// of a FULLTEXT or a SPATIAL index is not documented.
    private func isUseCounted(_ index: TableRules.Index) -> Bool {
        guard engine == .mysql || engine == .mariadb, let method = index.method else { return true }
        return ["BTREE", "HASH"].contains(method.uppercased())
    }

    /// Whether the server may look through it for the foreign keys of other
    /// tables. MySQL and MariaDB take an index that is not unique for that and
    /// do not count its use (observed on MySQL 8.4.13 and MariaDB 11.8.10). The
    /// columns of the key have to come first in it. On other engines a key
    /// refers to a unique one.
    private func servesAnotherTable(_ index: TableRules.Index, of table: SchemaObjectKey) -> Bool {
        guard engine == .mysql || engine == .mariadb,
              let keys = referred[names.folded([.object(table.database), .object(table.name)])],
              let first = index.parts.first?.text else { return false }
        return keys.contains { $0.contains(first) }
    }

    private func finding(for index: TableRules.Index, _ use: IndexUse, of table: SchemaObjectKey) -> Finding {
        let hasExpression = index.parts.contains { $0.isExpression == true }
        return Finding(
            place: .index(index.name, of: table), detail: .indexIdle(use, hasExpression: hasExpression),
            evidence: Evidence(
                count: use.isStartLoose ? .estimate : .exact, source: .counters(since: use.isStartLoose ? nil : use.countsSince),
                readAt: readAt
            ),
            mark: CatalogChecker.mark(CatalogChecker.definition(of: index)),
            suggestedSQL: use.isUnused && !hasExpression
                ? dialect?.dropObjectSQL(kind: .index, ref: TableRef(database: table.database, name: index.name)) : nil,
            suggestedFor: engine, formerIDs: StatisticsChecks.formerIDs(ofIndex: index.name, in: table.database)
        )
    }

    // MARK: Upkeep

    /// Twice the shares at which autovacuum acts by default, 20% and 10%
    /// (https://www.postgresql.org/docs/current/runtime-config-vacuum.html),
    /// so it is off or behind. Small tables are left out, by any of the numbers:
    /// that of the rows is old where nothing was analysed.
    ///
    /// A table without a number of rows was never analysed. That no ANALYZE is
    /// recorded is no finding by itself: a reset of the counters clears its
    /// date, and a table that does not change needs none. Low numbers prove
    /// nothing either then, see `SchemaTableHealth`, so it is a gap.
    private mutating func look(atTheUpkeepOf table: SchemaObjectKey, _ record: SchemaStatsRecord, _ health: SchemaTableHealth) {
        // Nil also for a partitioned table, which holds no rows. Why it is nil
        // for all tables is said by the reading.
        guard let dead = health.deadRows, let changed = health.changedSinceAnalyze else { return }
        var isVacuumBehind = false, isAnalyzeBehind = changed >= Self.leastRows
        if let rows = record.rows {
            let isLarge = max(rows, dead, changed) >= Self.leastRows
            isVacuumBehind = isLarge && dead > 0 && Double(dead) >= 0.4 * Double(rows)
            isAnalyzeBehind = isLarge && changed > 0 && Double(changed) >= 0.2 * Double(rows)
        }
        guard isAnalyzeBehind || isVacuumBehind else {
            let isLarge = record.rows.map { $0 >= Self.leastRows } ?? ((record.sizeBytes ?? .max) >= Self.leastRows * Self.leastRowSize)
            if isLarge, record.rows == nil || health.lastAnalyze == nil { add(.noStatistics, to: .upkeepBehind, of: table) }
            return
        }
        // The words tell each number that is there.
        let numbers = SchemaTableHealth(
            deadRows: isVacuumBehind ? dead : nil, changedSinceAnalyze: isAnalyzeBehind ? changed : nil,
            lastVacuum: isVacuumBehind ? health.lastVacuum : nil, lastAnalyze: isAnalyzeBehind ? health.lastAnalyze : nil
        )
        upkeep.append(Finding(
            place: SchemaAnnotation.Place(object: table), detail: .upkeepBehind(numbers),
            evidence: Evidence(count: .estimate, source: .counters(since: record.countsSince), readAt: readAt)
        ))
    }

    private static let leastRows: Int64 = 10_000
    /// A header of 23 bytes, filled up to 24, and a pointer of 4
    /// (https://www.postgresql.org/docs/current/storage-page-layout.html).
    private static let leastRowSize: Int64 = 28
}
