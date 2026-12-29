import BerryDriverKit
import BerryDriverPostgres
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Findings from the numbers")
struct StatisticsChecksTests {
    private typealias Object = SchemaSnapshot.Object

    private static let readAt = Date(timeIntervalSince1970: 1_796_083_200)  // 1 December 2026, 00:00 UTC

    private static func days(_ count: Int) -> Date { readAt - TimeInterval(count) * 86_400 }

    private static func table(_ name: String, indexes: [String] = [], foreignKeys: [TableRules.ForeignKey] = []) -> Object {
        let rules = TableRules(
            indexes: indexes.map { TableRules.Index(name: $0 + "_idx", method: "btree", isUnique: false, parts: [.init($0)]) },
            foreignKeys: foreignKeys
        )
        return Compared.table(name, [Compared.column("id", key: true)], rules: rules)
    }

    private static func numbers(
        _ object: Object, rows: Int64? = 50_000, size: Int64? = 8_000_000, health: SchemaTableHealth? = SchemaTableHealth(),
        indexes: [String: IndexUse] = [:]
    ) -> (SchemaObjectKey, TableStatistics) {
        let record = SchemaStatsRecord(
            profileID: UUID(), database: object.key.database, name: object.key.name, rows: rows, sizeBytes: size, updatedAt: readAt,
            health: health
        )
        return (object.key, TableStatistics(record: record, indexes: indexes))
    }

    private static func run(
        _ engine: SchemaSnapshot.Engine, _ objects: [Object], _ numbers: [(SchemaObjectKey, TableStatistics)]
    ) throws -> StatisticsResult {
        try StatisticsChecks.run(
            on: Compared.snapshot(engine, objects), Dictionary(uniqueKeysWithValues: numbers), readAt: readAt, dialect: PostgresDialect()
        )
    }

    private static func run(_ objects: [Object], _ numbers: [(SchemaObjectKey, TableStatistics)]) throws -> StatisticsResult {
        try run(.postgres, objects, numbers)
    }

    private static func key(
        _ column: String, last: Decimal?, unknown: SchemaKeyUse.Unknown? = nil, isLookedUp: Bool = false
    ) -> SchemaKeyUse {
        SchemaKeyUse(
            column: column, type: "integer", last: last, first: 0, limit: 1_000, isCycling: false, unknown: unknown, isLookedUp: isLookedUp
        )
    }

    /// Without a use in the readings of so many days, on a server that counts
    /// for longer.
    private static func watched(_ count: Int, isStartLoose: Bool = false, isOnStandby: Bool = false) -> IndexUse {
        IndexUse(
            scans: 0, countsSince: days(400), watchedSince: days(count), watchedUntil: readAt, isOnStandby: isOnStandby,
            isStartLoose: isStartLoose
        )
    }

    /// What was found about one table with one index `note_idx`.
    private static func note(_ use: IndexUse, on engine: SchemaSnapshot.Engine = .postgres) throws -> StatisticsResult {
        let orders = table("orders", indexes: ["note"])
        return try run(engine, [orders], [numbers(orders, indexes: ["note_idx": use])])
    }

    // MARK: Keys

    @Test func keyBelowHalfIsSilent() throws {
        let orders = Self.table("orders")
        let result = try Self.run([orders], [Self.numbers(orders, health: SchemaTableHealth(keys: [Self.key("id", last: 499)]))])
        #expect(result.found.isEmpty && result.gaps.isEmpty)
    }

    @Test func keysAreInOrderOfWhatIsLeft() throws {
        let objects = ["a", "b", "c"].map { Self.table($0) }
        let numbers = zip(objects, [500, 910, 700]).map { object, last in
            Self.numbers(object, health: SchemaTableHealth(keys: [Self.key("id", last: Decimal(last))]))
        }
        let found = try Self.run(objects, numbers).found
        #expect(found.map(\.table.name) == ["b", "c", "a"] && found.allSatisfy { $0.check == .keyNearLimit && $0.place.column == "id" })
        #expect(found.first?.detail == Finding.Detail.nearLimit(Self.key("id", last: 910)))
        #expect(found.first?.evidence == Evidence(count: .exact, source: .catalog, readAt: Self.readAt))
        // An answer stays while the counter goes on.
        #expect(Set(found.map(\.mark)).count == 1 && found.first?.mark != nil && found.map(\.usedPercent) == [91, 70, 50])

        let kept = try Self.run(.mysql, objects, numbers).found.first?.evidence
        #expect(kept == Evidence(count: .estimate, source: .catalog, readAt: Self.readAt, isKeptForADay: true))
        let current = Self.numbers(objects[0], health: SchemaTableHealth(keys: [Self.key("id", last: 910, isLookedUp: true)]))
        let lookedUp = try Self.run(.mysql, objects, [current]).found.first?.evidence
        #expect(lookedUp == Evidence(count: .estimate, source: .catalog, readAt: Self.readAt))
    }

    @Test func unknownKeyIsAGapWithItsReason() throws {
        let objects = ["a", "b", "c"].map { Self.table($0) }
        let keys = [
            [Self.key("id", last: nil, unknown: .noRight), Self.key("no", last: nil, unknown: .noRight)],
            [Self.key("id", last: nil, unknown: .neverUsed)],
            [Self.key("id", last: nil, unknown: .noRight), Self.key("no", last: nil, unknown: .onStandby)],
        ]
        let result = try Self.run(objects, zip(objects, keys).map { Self.numbers($0, health: SchemaTableHealth(keys: $1)) })
        #expect(result.found.isEmpty)
        #expect(result.gaps == [
            FindingGap(check: .keyNearLimit, reason: .missingRight("USAGE ON SEQUENCE"), tables: 2),
            FindingGap(check: .keyNearLimit, reason: .serverDoesNotCount("pg_is_in_recovery() = true"), tables: 1),
        ])
    }

    // MARK: Indexes

    /// On the first day hundreds of indexes have no use.
    @Test func zeroScansOnTheFirstDayWait() throws {
        let orders = Self.table("orders", indexes: ["a", "b", "c"])
        let uses = ["a_idx": Self.watched(3), "b_idx": IndexUse(scans: 0, countsSince: Self.days(400)), "c_idx": IndexUse(scans: 7)]
        let result = try Self.run([orders], [Self.numbers(orders, indexes: uses)])
        #expect(result.found.isEmpty && result.waiting == IndexesWaiting(indexes: 2, daysWatched: 3))
        #expect(try Self.note(IndexUse(scans: 0, countsSince: Self.days(400))).waiting == IndexesWaiting(indexes: 1))
    }

    @Test func lastScanAYearAgoIsFoundOnTheFirstDay() throws {
        let result = try Self.note(IndexUse(scans: 7, countsSince: Self.days(400), lastScan: Self.days(365)))
        let finding = try #require(result.found.first)
        #expect(finding.check == .indexIdle && finding.place == .index("note_idx", of: finding.table) && finding.suggestedSQL == nil)
        #expect(finding.evidence.source == .counters(since: Self.days(400)))
        #expect(try Self.note(IndexUse(scans: 7, countsSince: Self.days(400), lastScan: Self.days(29))).found.isEmpty)
    }

    @Test func dropStatementOnlyInAKnownPeriod() throws {
        let known = try #require(try Self.note(Self.watched(35)).found.first)
        #expect(known.suggestedSQL == #"DROP INDEX "public"."note_idx";"# && known.evidence.count == .exact)
        let advice = FindingWords.explanation(known, in: .english)
        for words in ["standby or replica", "gone on a standby as well", "a month, a quarter or a year", "locks the whole table"] {
            #expect(advice.contains(words))
        }
        #expect(known.formerIDs == ["index.unused.public.note_idx", "index.unused.note_idx"])
        #expect(try Self.note(Self.watched(29)).found.isEmpty)

        // A month can have 31 days, so the question comes before the statement.
        for days in [30, 34] {
            let early = try #require(try Self.note(Self.watched(days)).found.first)
            #expect(early.suggestedSQL == nil)
            let from = FindingWords.Speech(.english).day(Self.days(days - 35))
            #expect(FindingWords.explanation(early, in: .english).contains("a statement to drop it from \(from) on"))
        }

        let loose = try #require(try Self.note(Self.watched(90, isStartLoose: true), on: .mysql).found.first)
        #expect(loose.suggestedSQL == nil && !FindingWords.explanation(loose, in: .english).contains("drop"))
        #expect(loose.evidence == Evidence(count: .estimate, source: .counters(since: nil), readAt: Self.readAt))
        #expect(FindingWords.explanation(loose, in: .english).contains("The counters can have been cleared in between"))
    }

    /// PostgreSQL plans with the statistics of the expression, also where no
    /// query reads the index.
    @Test func indexOnAnExpressionHasNoStatement() throws {
        var rules = TableRules()
        rules.indexes = [TableRules.Index(name: "i", method: "btree", isUnique: false, parts: [.init("lower(note)", isExpression: true)])]
        let orders = Compared.table("orders", [Compared.column("id", key: true)], rules: rules)
        let found = try #require(try Self.run([orders], [Self.numbers(orders, indexes: ["i": Self.watched(90)])]).found.first)
        #expect(found.suggestedSQL == nil)
        #expect(FindingWords.explanation(found, in: .english).contains("statistics about the expression"))
    }

    /// Whether MySQL counts the use of such an index is not known.
    @Test func fullTextIndexIsNotCheckedOnMySQL() throws {
        var rules = TableRules()
        rules.indexes = ["FULLTEXT", "SPATIAL", "BTREE"].map {
            TableRules.Index(name: $0, method: $0, isUnique: false, parts: [.init("note")])
        }
        let orders = Compared.table("orders", [Compared.column("id", key: true)], rules: rules)
        let use = Self.watched(90, isStartLoose: true)
        let numbers = Self.numbers(orders, indexes: ["FULLTEXT": use, "SPATIAL": use, "BTREE": use])
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            let result = try Self.run(engine, [orders], [numbers])
            #expect(result.found.map(\.place.column) == ["BTREE"] && result.waiting == nil)
            #expect(result.gaps.contains(FindingGap(check: .indexIdle, reason: .notGiven, tables: 1)))
        }
    }

    @Test func standbyFindsNoIdleIndex() throws {
        let uses = [
            Self.watched(90, isOnStandby: true),
            IndexUse(scans: 7, countsSince: Self.days(400), isOnStandby: true, lastScan: Self.days(365)),
        ]
        for use in uses {
            let result = try Self.note(use)
            #expect(result.found.isEmpty && result.waiting == nil)
            #expect(result.gaps == [FindingGap(check: .indexIdle, reason: .serverDoesNotCount("pg_is_in_recovery() = true"))])
        }
        let settings: [(engine: SchemaSnapshot.Engine, setting: String)] = [
            (.mysql, "read_only = ON"), (.sqlserver, "Updateability = READ_ONLY"),
        ]
        for (engine, setting) in settings {
            let result = try Self.note(uses[0], on: engine)
            #expect(result.found.isEmpty)
            #expect(result.gaps.contains(FindingGap(check: .indexIdle, reason: .serverDoesNotCount(setting))))
        }
    }

    /// InnoDB does not count its own lookups for a foreign key, neither in the
    /// table of the key nor in the one it refers to.
    @Test func indexThatAForeignKeyNeedsIsNotIdle() throws {
        let key = Compared.key(nil, ["customer_id"], to: "customers", ["code"])
        let orders = Self.table("orders", indexes: ["customer_id", "note"], foreignKeys: [key])
        let customers = Self.table("customers", indexes: ["code"])
        let use = Self.watched(90, isStartLoose: true)
        let numbers = [
            Self.numbers(orders, indexes: ["customer_id_idx": use, "note_idx": use]), Self.numbers(customers, indexes: ["code_idx": use]),
        ]
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            let result = try Self.run(engine, [orders, customers], numbers)
            #expect(result.found.map(\.place.column) == ["note_idx"] && result.waiting == nil)
        }
        // On PostgreSQL a key refers to a unique index, so this one is another.
        #expect(try Self.run([orders, customers], numbers).found.map(\.place.column) == ["code_idx", "note_idx"])
    }

    /// One over some rows, one with the first column of two alone, and one with
    /// the column in second place.
    @Test func indexThatMayServeAForeignKeyIsNotIdle() throws {
        let keys = [
            Compared.key(nil, ["customer_id"], to: "customers", ["id"]),
            Compared.key(nil, ["tenant_id", "parent_id"], to: "parents", ["tenant_id", "id"]),
        ]
        var rules = try #require(Self.table("orders", indexes: ["customer_id", "tenant_id", "note"], foreignKeys: keys).rules)
        rules.indexes[0].filter = "(customer_id IS NOT NULL)"
        rules.indexes.append(TableRules.Index(name: "behind_idx", method: "btree", isUnique: false, parts: [.init("note"), .init("customer_id")]))
        let orders = Compared.table("orders", [Compared.column("id", key: true)], rules: rules)
        let use = Self.watched(90)
        let numbers = Self.numbers(
            orders, indexes: ["customer_id_idx": use, "tenant_id_idx": use, "note_idx": use, "behind_idx": use]
        )
        #expect(try Self.run([orders], [numbers]).found.map(\.place.column) == ["note_idx"])
    }

    /// Without a row for the index, and without its table.
    @Test func indexWithoutANumberIsAGap() throws {
        let orders = Self.table("orders", indexes: ["a", "b"]), added = Self.table("added", indexes: ["a"])
        let result = try Self.run(.mysql, [orders, added], [Self.numbers(orders, indexes: ["a_idx": Self.watched(3, isStartLoose: true)])])
        #expect(result.waiting?.indexes == 1)
        #expect(result.gaps.filter { $0.check == .indexIdle } == [FindingGap(check: .indexIdle, reason: .notGiven, tables: 2)])
        #expect(try Self.note(IndexUse(scans: 0, isCounted: false)).gaps.isEmpty)
    }

    /// The server has no row of any index, so no table was checked, also
    /// where one table alone has an index.
    @Test func noNumberOfAnyIndexIsAGapForAllTables() throws {
        let orders = Self.table("orders", indexes: ["note"]), plain = Self.table("plain")
        func gaps(_ engine: SchemaSnapshot.Engine, _ objects: [Object]) throws -> [FindingGap] {
            let result = try Self.run(engine, objects, objects.map { Self.numbers($0) })
            #expect(result.found.isEmpty && result.waiting == nil)
            return result.gaps.filter { $0.check == .indexIdle }
        }
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            #expect(try gaps(engine, [orders, plain]) == [FindingGap(check: .indexIdle, reason: .notGiven)])
            // There is nothing to count.
            #expect(try gaps(engine, [plain]).isEmpty)
            var unread = plain
            unread.unrecorded = ["indexes"]
            #expect(try gaps(engine, [unread]) == [FindingGap(check: .indexIdle, reason: .notGiven, tables: 1)])
        }
    }

    @Test func rulesThatWereNotReadGiveNoFinding() throws {
        var orders = Self.table("orders", indexes: ["note"])
        orders.unrecorded = ["foreign_keys"]
        let result = try Self.run([orders], [Self.numbers(orders, indexes: ["note_idx": Self.watched(90)])])
        #expect(result.found.isEmpty && result.gaps == [FindingGap(check: .indexIdle, reason: .notGiven, tables: 1)])
    }

    // MARK: Age and upkeep

    @Test func oldTransactionIDsBeginAtABillion() throws {
        let objects = ["a", "b"].map { Self.table($0) }
        let numbers = zip(objects, [999_999_999, 1_000_000_000]).map { object, age in
            Self.numbers(object, health: SchemaTableHealth(transactionAge: Int64(age)))
        }
        let found = try Self.run(objects, numbers).found
        #expect(found.map(\.detail) == [.oldTransactionIDs(age: 1_000_000_000)] && found.first?.table.name == "b")
    }

    /// The schema has only the table that is divided.
    @Test func partitionsAreLookedAtToo() throws {
        let events = Self.table("events", indexes: ["note"])
        let old = SchemaTableHealth(deadRows: 40_000, changedSinceAnalyze: 0, transactionAge: 1_500_000_000)
        let numbers = ["events_2", "events_1"].map { Self.numbers(Self.table($0), health: old, indexes: ["note_idx": Self.watched(90)]) }
        let result = try Self.run([events], [Self.numbers(events, rows: nil, size: nil)] + numbers)
        #expect(result.found.map(\.table.name) == ["events_1", "events_2", "events_1", "events_2"])
        #expect(result.found.map(\.check) == [.oldTransactionIDs, .oldTransactionIDs, .upkeepBehind, .upkeepBehind])
        #expect(result.gaps == [FindingGap(check: .indexIdle, reason: .notGiven, tables: 1)])
    }

    private static func upkeep(
        rows: Int64?, size: Int64 = 8_000_000, dead: Int64 = 0, changed: Int64 = 0, analyzed: Int64? = 1_790_000_000
    ) throws -> (found: SchemaTableHealth?, gaps: [FindingGap]) {
        let orders = table("orders")
        let health = SchemaTableHealth(deadRows: dead, changedSinceAnalyze: changed, lastVacuum: 1_780_000_000, lastAnalyze: analyzed)
        let result = try run([orders], [numbers(orders, rows: rows, size: size, health: health)])
        guard case .upkeepBehind(let found)? = result.found.first?.detail else { return (nil, result.gaps) }
        return (found, result.gaps)
    }

    /// The words tell only the number that is too high.
    @Test func upkeepIsBehindAtTwiceTheDefaults() throws {
        #expect(try Self.upkeep(rows: 50_000, dead: 19_999, changed: 9_999).found == nil)
        #expect(try Self.upkeep(rows: 50_000, dead: 20_000, changed: 9_999).found
            == SchemaTableHealth(deadRows: 20_000, lastVacuum: 1_780_000_000))
        #expect(try Self.upkeep(rows: 50_000, dead: 19_999, changed: 10_000).found
            == SchemaTableHealth(changedSinceAnalyze: 10_000, lastAnalyze: 1_790_000_000))
        #expect(try Self.upkeep(rows: 900, dead: 900, changed: 900).found == nil)
        // The number of rows is as old as the last ANALYZE.
        #expect(try Self.upkeep(rows: 900, changed: 5_000_000).found?.changedSinceAnalyze == 5_000_000)
    }

    /// A reset, which a crash is too, clears the date of the last ANALYZE and
    /// sets both numbers to 0, whatever the table holds.
    @Test func resetCountersDoNotSayNeverAnalysed() throws {
        let reset = try Self.upkeep(rows: 50_000, analyzed: nil)
        #expect(reset.found == nil && reset.gaps == [FindingGap(check: .upkeepBehind, reason: .noStatistics, tables: 1)])
        #expect(try Self.upkeep(rows: 50_000).gaps.isEmpty && Self.upkeep(rows: 900, analyzed: nil).gaps.isEmpty)
        let changed = try #require(try Self.upkeep(rows: 50_000, changed: 20_000, analyzed: nil).found)
        let finding = Finding(
            place: SchemaAnnotation.Place(object: Self.table("orders").key), detail: .upkeepBehind(changed),
            evidence: Evidence(count: .estimate)
        )
        #expect(FindingWords.explanation(finding, in: .english).contains("no ANALYZE is recorded since the counters of the server began"))
    }

    @Test func tableWithoutANumberOfRowsIsNotCalledFine() throws {
        #expect(try Self.upkeep(rows: nil, changed: 10_000, analyzed: nil).found?.changedSinceAnalyze == 10_000)
        let unknown = try Self.upkeep(rows: nil, changed: 40)
        #expect(unknown.found == nil && unknown.gaps == [FindingGap(check: .upkeepBehind, reason: .noStatistics, tables: 1)])
        // It is too small to hold so many rows.
        #expect(try Self.upkeep(rows: nil, size: 200_000, changed: 40).gaps.isEmpty)
    }

    // MARK: What is not known

    @Test func engineWithoutTheNumbersSaysSo() throws {
        let orders = Self.table("orders")
        func missing(_ engine: SchemaSnapshot.Engine) throws -> [Finding.Check] {
            try Self.run(engine, [orders], []).gaps.map { gap in
                #expect(gap.reason == .engineHasNone && gap.tables == nil)
                return gap.check
            }
        }
        #expect(try missing(.postgres).isEmpty)
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb, .sqlserver] {
            #expect(try missing(engine) == [.oldTransactionIDs, .upkeepBehind])
        }
        #expect(try missing(.sqlite) == [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind])
    }

    @Test func tableThatIsNewerThanTheNumbersIsAGap() throws {
        let orders = Self.table("orders"), added = Self.table("added"), view = Compared.view("recent", "SELECT 1")
        let gaps = try Self.run([orders, added, view], [Self.numbers(orders, indexes: ["a": IndexUse(scans: 1)])]).gaps
        #expect(gaps == [Finding.Check.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind].map {
            FindingGap(check: $0, reason: .notGiven, tables: 1)
        })
    }

    /// Of all that these checks say.
    @Test func noForecastInAnyWord() throws {
        let orders = Self.table("orders", indexes: ["note"])
        let health = SchemaTableHealth(
            keys: [Self.key("id", last: 990)], deadRows: 40_000, changedSinceAnalyze: 40_000, transactionAge: 1_900_000_000
        )
        let found = try Self.run([orders], [Self.numbers(orders, health: health, indexes: ["note_idx": Self.watched(30)])]).found
        #expect(found.map(\.check) == [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind])
        for finding in found {
            let words = (FindingWords.title(finding, in: .english) + " " + FindingWords.explanation(finding, in: .english)).lowercased()
            for forecast in ["will run out", "will be full", "days left", "at this rate", "expected"] {
                #expect(!words.contains(forecast), "\(words)")
            }
        }
    }

    @Test func cancelledCheckThrows() async {
        let orders = Self.table("orders")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try Self.run([orders], [])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
