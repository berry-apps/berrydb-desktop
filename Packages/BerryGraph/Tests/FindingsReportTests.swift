import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Report of findings")
struct FindingsReportTests {
    private typealias Object = SchemaSnapshot.Object

    private static let readAt = Annotated.now
    private static let numberChecks: [Finding.Check] = [.keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind]

    private static func withoutKey(_ name: String, in schema: String? = "public", rules: TableRules? = TableRules()) -> Object {
        Compared.table(name, in: schema, [Compared.column("note", "text")], rules: rules)
    }

    private static func row(
        _ name: String, in schema: String? = "public", size: Int64? = 8_192, health: SchemaTableHealth? = SchemaTableHealth(keys: []),
        indexes: [String: SchemaIndexCounters]? = nil
    ) throws -> SchemaStatsRecord {
        let json = try indexes.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return SchemaStatsRecord(
            profileID: UUID(), database: schema, name: name, rows: 10, sizeBytes: size, indexStats: json, updatedAt: readAt, health: health
        )
    }

    private static func once(
        _ objects: [Object], _ rows: [SchemaStatsRecord] = [], gaps: [FindingGap] = [], answers: [SchemaAnnotation] = [],
        dismissals: [String: Date] = [:]
    ) throws -> FindingsReport {
        try FindingsReport.once(
            Compared.snapshot(.postgres, objects), StatsReading(rows: rows, gaps: gaps), answers: answers, dismissals: dismissals,
            measurements: [:], dialect: nil
        )
    }

    // MARK: Dismissed in an earlier version

    @Test func dismissalOfAnEarlierVersionStaysAside() throws {
        let day = Date(timeIntervalSince1970: 500_000)
        for id in ["schema.missing_pk.public.logs", "schema.missing_pk.logs"] {
            let report = try Self.once([Self.withoutKey("logs"), Self.withoutKey("events")], dismissals: [id: day, "index.unused.x": day])
            #expect(report.items.map(\.finding.table.name) == ["events", "logs"])
            #expect(report.items.map(\.state) == [.open, .setAside] && report.items.map(\.dismissedBefore) == [nil, day])
            #expect(report.items.map(\.dismissedAs) == [[], [id]])
        }
    }

    /// Nothing says which of them was meant.
    @Test func formerIDOfTwoTablesDismissesNeither() throws {
        let logs = [Self.withoutKey("logs", in: "archive"), Self.withoutKey("logs", in: "shop")]
        let both = try Self.once(logs, dismissals: ["schema.missing_pk.logs": Self.readAt])
        #expect(both.items.count == 2 && both.items.allSatisfy { $0.state == .open })
        let one = try Self.once(logs, dismissals: ["schema.missing_pk.shop.logs": Self.readAt])
        #expect(one.items.map(\.state) == [.open, .setAside])
    }

    /// The former ID of the table `shop.logs` is the one that `logs` in the
    /// schema `shop` has.
    @Test func idOfAnotherFindingIsNoFormerOne() throws {
        let dotted = Self.withoutKey("shop.logs", in: "crm"), dismissals = ["schema.missing_pk.shop.logs": Self.readAt]
        let both = try Self.once([dotted, Self.withoutKey("logs", in: "shop")], dismissals: dismissals)
        #expect(both.items.map(\.finding.table.database) == ["shop", "crm"] && both.items.map(\.state) == [.setAside, .open])
        #expect(both.items.map(\.dismissedAs) == [["schema.missing_pk.shop.logs"], []])
        #expect(try Self.once([dotted], dismissals: dismissals).items.map(\.state) == [.setAside])
    }

    /// The one that is still watched can have been the one that was meant.
    @Test func dismissalOfOneOfTwoIndexesNamesItsSchema() throws {
        let day = Date(timeIntervalSince1970: 500_000), now = Int64(Self.readAt.timeIntervalSince1970)
        let index = TableRules.Index(name: "idx_day", method: "btree", isUnique: false, parts: [.init("day")])
        func state(_ id: String, in schemas: [String]) throws -> [FindingsReport.State] {
            let objects = schemas.map {
                Compared.table("events", in: $0, [Compared.column("id", key: true)], rules: TableRules(indexes: [index]))
            }
            // The last use in `a` is long ago, and `b` has none so far.
            let rows = try schemas.map { schema in
                let old = SchemaIndexCounters(idxScan: 7, countsSince: now - 9_000_000, lastScan: now - 4_000_000)
                let none = SchemaIndexCounters(idxScan: 0, countsSince: now - 9_000_000)
                return try Self.row("events", in: schema, indexes: ["idx_day": schema == "a" ? old : none])
            }
            let report = try Self.once(objects, rows, dismissals: [id: day])
            #expect(report.items.map(\.finding.place) == [Annotated.index("idx_day", of: "events", in: "a")])
            return report.items.map(\.state)
        }
        #expect(try state("index.unused.idx_day", in: ["a", "b"]) == [.open])
        #expect(try state("index.unused.a.idx_day", in: ["a", "b"]) == [.setAside])
        #expect(try state("index.unused.idx_day", in: ["a"]) == [.setAside])
    }

    @Test func answerCountsBeforeAnOldDismissal() throws {
        func state(_ answer: SchemaAnnotation.State) throws -> FindingsReport.State? {
            let entry = Annotated.answer("Only a log", to: .noPrimaryKey, at: Annotated.place("logs"), state: answer)
            return try Self.once(
                [Self.withoutKey("logs")], answers: [entry], dismissals: ["schema.missing_pk.logs": Self.readAt]
            ).items.first?.state
        }
        #expect(try state(.confirmed) == .answered && state(.dismissed) == .setAside && state(.suggested) == .setAside)
    }

    // MARK: Answers

    /// The indexes were not read, so nobody knows whether a unique key came
    /// since.
    @Test func answerIsNotOldWhereTheMarkIsNotKnown() throws {
        let read = try #require(try Self.once([Self.withoutKey("logs")]).items.first?.finding)
        let entry = Annotated.answer("Only a log", to: .noPrimaryKey, at: read.place, seen: AnnotationFacts(read))
        #expect(try Self.once([Self.withoutKey("logs")], answers: [entry]).items.first?.answer?.isChanged == false)
        let unread = try Self.once([Self.withoutKey("logs", rules: nil)], answers: [entry]).items.first
        #expect(unread?.finding.mark == nil && unread?.state == .answered && unread?.answer?.isChanged == nil)
    }

    @Test func answerWithoutItsFindingIsNoLongerFound() throws {
        let entry = Annotated.answer("Only a log", to: .noPrimaryKey, at: Annotated.place("logs"))
        let withKey = Compared.table("logs", [Compared.column("id", key: true)])
        #expect(try Self.once([withKey], answers: [entry]).noLongerFound.map { $0.entry } == [entry])
        #expect(try Self.once([Self.withoutKey("logs")], answers: [entry]).noLongerFound.isEmpty)
    }

    /// The server began to count anew, so the index is watched again.
    @Test func indexThatIsWatchedAgainIsNotGone() throws {
        let entry = Annotated.answer("For the audit", to: .indexIdle, at: Annotated.index("orders_note"))
        let index = TableRules.Index(name: "orders_note", method: "btree", isUnique: false, parts: [.init("note")])
        let other = TableRules.Index(name: "orders_day", method: "btree", isUnique: false, parts: [.init("day")])
        func lost(_ indexes: [TableRules.Index]) throws -> [SchemaAnnotation] {
            let table = Compared.table("orders", [Compared.column("id", key: true)], rules: TableRules(indexes: indexes))
            let unused = SchemaIndexCounters(idxScan: 0, countsSince: 900_000)
            let counters = Dictionary(uniqueKeysWithValues: indexes.map { ($0.name, unused) })
            let report = try Self.once([table], [Self.row("orders", indexes: counters)], answers: [entry])
            #expect(report.waiting?.indexes == indexes.count && report.ran.contains(.indexIdle))
            return report.noLongerFound.map { $0.entry }
        }
        #expect(try lost([index, other]).isEmpty)
        #expect(try lost([other]) == [entry])
    }

    /// The server has the index without a use since `readAt` less 40 days, and
    /// earlier readings saw the same.
    @Test func earlierReadingsTellHowLongAnIndexHadNoUse() throws {
        let start = Self.readAt - 40 * 86_400
        let index = TableRules.Index(name: "orders_note", method: "btree", isUnique: false, parts: [.init("note")])
        let orders = Compared.table("orders", [Compared.column("id", key: true)], rules: TableRules(indexes: [index]))
        let counters = SchemaIndexCounters(idxScan: 0, countsSince: Int64(start.timeIntervalSince1970), oid: 7)
        let reading = StatsReading(rows: [try Self.row("orders", indexes: ["orders_note": counters])], gaps: [])
        func report(_ watches: [SchemaIndexWatch]) throws -> FindingsReport {
            try FindingsReport.once(Compared.snapshot(.postgres, [orders]), reading, watches: watches, answers: [], dialect: nil)
        }
        func watch(oid: Int64) -> SchemaIndexWatch {
            SchemaIndexWatch(
                database: "public", table: "orders", index: "orders_note", watchedSince: start, countsSince: start, scans: 0,
                lastReadAt: Self.readAt, oid: oid, readings: 40
            )
        }
        func idle(_ report: FindingsReport) -> [String?] {
            report.items.map(\.finding).filter { $0.check == .indexIdle }.map(\.place.column)
        }
        let watched = try report([watch(oid: 7)])
        #expect(idle(watched) == ["orders_note"] && watched.waiting == nil)
        // One of another index with the same name says nothing about this one.
        for watches in [[], [watch(oid: 8)]] {
            let alone = try report(watches)
            #expect(idle(alone).isEmpty && alone.waiting?.indexes == 1)
        }
    }

    /// The server answered, and named no index.
    @Test func answerAboutAnIndexWithoutANumberIsNotGone() throws {
        let entry = Annotated.answer("For the audit", to: .indexIdle, at: Annotated.index("orders_note"))
        let index = TableRules.Index(name: "orders_note", method: "BTREE", isUnique: false, parts: [.init("note")])
        let orders = Compared.table("orders", [Compared.column("id", key: true)], rules: TableRules(indexes: [index]))
        func report(_ engine: SchemaSnapshot.Engine, gaps: [FindingGap] = []) throws -> FindingsReport {
            try FindingsReport.once(
                Compared.snapshot(engine, [orders]), StatsReading(rows: [Self.row("orders")], gaps: gaps), answers: [entry], dialect: nil
            )
        }
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            let silent = try report(engine)
            #expect(silent.gaps.filter { $0.check == .indexIdle } == [FindingGap(check: .indexIdle, reason: .notGiven)])
            #expect(!silent.ran.contains(.indexIdle) && silent.ran.contains(.keyNearLimit))
            #expect(silent.noLongerFound.isEmpty && silent.waiting == nil)
            // The reason that the reading gave says more.
            let isOff = FindingGap(check: .indexIdle, reason: .serverDoesNotCount("performance_schema = OFF"))
            let told = try report(engine, gaps: [isOff])
            #expect(told.gaps.filter { $0.check == .indexIdle } == [isOff] && told.noLongerFound.isEmpty)
        }
    }

    // MARK: What was not checked

    @Test func gapsAreOneListWithoutDoubles() throws {
        let gaps = [
            FindingGap(check: .indexIdle, reason: .serverDoesNotCount("track_counts = off")),
            FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 2), FindingGap(check: .indexIdle, reason: .notGiven, tables: 1),
        ]
        // `added` has no row, so each of these checks leaves it out.
        let tables = ["orders", "items", "added"].map { Compared.table($0, [Compared.column("id", key: true)]) }
        let unread = SchemaTableHealth()
        let rows = [
            try Self.row("orders", health: unread, indexes: ["x": SchemaIndexCounters(idxScan: 1)]), try Self.row("items", health: unread),
        ]
        let report = try Self.once(tables, rows, gaps: gaps)
        #expect(report.gaps == [
            FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 3),
            FindingGap(check: .oldTransactionIDs, reason: .notGiven, tables: 1), gaps[0],
            FindingGap(check: .upkeepBehind, reason: .notGiven, tables: 1),
        ])
        // The first left out every table, and the third did not run at all.
        #expect(Set(Self.numberChecks).intersection(report.ran) == [.oldTransactionIDs, .upkeepBehind])
        #expect(report.pending.isEmpty && report.ran.count == 13)
    }

    /// It has two sequences that were not read, each for a reason of its own.
    @Test func aTableWithTwoReasonsCountsOnce() throws {
        func use(_ column: String, _ unknown: SchemaKeyUse.Unknown?) -> SchemaKeyUse {
            SchemaKeyUse(column: column, type: "integer", last: unknown == nil ? 5 : nil, first: 1, limit: 100, isCycling: false, unknown: unknown)
        }
        let twice = SchemaTableHealth(keys: [use("id", .noRight), use("no", .onStandby)])
        func report(_ other: SchemaTableHealth) throws -> FindingsReport {
            let tables = ["orders", "items"].map { Compared.table($0, [Compared.column("id", key: true)]) }
            return try Self.once(tables, [Self.row("orders", health: twice), Self.row("items", health: other)])
        }
        let half = try report(SchemaTableHealth(keys: [use("id", nil)]))
        #expect(half.gaps.filter { $0.check == .keyNearLimit }.map(\.tables) == [1, 1] && half.ran.contains(.keyNearLimit))
        #expect(try !report(twice).ran.contains(.keyNearLimit))
    }

    /// The reading counts a locked table, and the checks find no row for it.
    @Test func aTableThatTheReadingLeftOutCountsOnce() throws {
        let tables = ["orders", "items"].map { Compared.table($0, [Compared.column("id", key: true)]) }
        let locked = [Finding.Check.keyNearLimit, .indexIdle].map { FindingGap(check: $0, reason: .tookTooLong, tables: 1) }
        func ran(_ tables: [Object]) throws -> [Finding.Check] {
            let reading = StatsReading(rows: [try Self.row("orders", indexes: ["x": SchemaIndexCounters(idxScan: 1)])], gaps: locked)
            return try FindingsReport.once(Compared.snapshot(.sqlserver, tables), reading, answers: [], dialect: nil).ran
        }
        #expect(try Set(ran(tables)).isSuperset(of: [.keyNearLimit, .indexIdle]))
        // Of the only table that is left there is no number.
        #expect(try Set(ran([tables[1]])).isDisjoint(with: [.keyNearLimit, .indexIdle]))
    }

    /// Its rows are those of its partitions, whose keys nobody looks at.
    @Test func aPartitionIsNoTableOfTheKeys() throws {
        let orders = Compared.table("orders", [Compared.column("id", key: true)])
        let rows = [try Self.row("orders", health: SchemaTableHealth()), try Self.row("orders_2026")]
        let report = try Self.once([orders], rows, gaps: [FindingGap(check: .keyNearLimit, reason: .tookTooLong, tables: 1)])
        #expect(!report.ran.contains(.keyNearLimit) && report.ran.contains(.upkeepBehind))
    }

    @Test func aTableThatWasNotAskedForSaysWhy() throws {
        var rules = TableRules()
        rules.leaveOpen(["indexes", "constraints", "foreign_keys"])
        rules.isBeyondLooks = true
        let tables = [Self.withoutKey("logs", rules: rules), Compared.table("orders", [Compared.column("id", key: true)])]
        let report = try FindingsReport.once(Compared.snapshot(.mariadb, tables), StatsReading(), answers: [], dialect: nil)
        for check in [Finding.Check.noPrimaryKey, .indexRepeated, .foreignKeyUnindexed, .likelyRelationship] {
            let gaps = report.gaps.filter { $0.check == check }
            #expect(gaps == [FindingGap(check: check, reason: .overLimit(50), tables: 1)], "\(check.rawValue)")
            #expect(report.ran.contains(check), "\(check.rawValue)")
        }
    }

    /// Without rows, without the gaps of the reading, and with rows of a
    /// version that did not ask for what the checks need.
    @Test func numbersThatWereNotReadAreNotChecked() throws {
        let orders = Compared.table("orders", [Compared.column("id", key: true)])
        let snapshot = Compared.snapshot(.postgres, [orders])
        let stale = [FindingGap(check: .indexIdle, reason: .tookTooLong)]
        let readings: [(rows: [SchemaStatsRecord], gaps: [FindingGap]?)] = [
            (rows: [], gaps: nil), (rows: [try Self.row("orders")], gaps: nil), (rows: [try Self.row("orders", health: nil)], gaps: stale),
        ]
        for reading in readings {
            let report = try CheckedSchema(snapshot, rows: reading.rows, gaps: reading.gaps, measurements: [:], dialect: nil)
                .report(answers: [])
            #expect(report.gaps == Self.numberChecks.map { FindingGap(check: $0, reason: .notGiven) })
            #expect(Set(report.ran).isDisjoint(with: Self.numberChecks) && report.ran.count == 11)
            // The sizes were known before.
            #expect((report.sizes == nil) == reading.rows.isEmpty)
        }
        let file = try CheckedSchema(Compared.snapshot(.sqlite, [orders]), rows: [], gaps: nil, measurements: [:], dialect: nil)
            .report(answers: [])
        #expect(Self.numberChecks.allSatisfy { file.gaps.contains(FindingGap(check: $0, reason: .engineHasNone)) })
        #expect(!file.gaps.contains { $0.reason == .notGiven })
    }

    /// It is the reason why there are no rows.
    @Test func refusalOfTheReadingIsSaid() throws {
        let refused = Self.numberChecks.map { FindingGap(check: $0, reason: .missingRight("SELECT")) }
        #expect(try Self.once([Self.withoutKey("logs")], gaps: refused).gaps == refused)
    }

    /// What the server leaves out is no gap of any check.
    @Test func reportSaysWhatItDoesNotCover() throws {
        func report(
            _ engine: SchemaSnapshot.Engine, sees: Bool?, schemas: [String]? = nil, _ objects: [Object] = [Self.withoutKey("logs", in: "shop")]
        ) throws -> FindingsReport {
            var snapshot = SchemaSnapshot(
                engine: engine, version: "1", readAt: Self.readAt, schemas: ["shop"], objects: objects,
                facts: sees.map { CatalogFacts(database: "shop", collation: nil, seesEverything: $0) }
            )
            snapshot.limitedTo = schemas
            return try FindingsReport.once(snapshot, StatsReading(), answers: [], dialect: nil)
        }
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb, .sqlserver] {
            #expect(try report(engine, sees: true).seesEverything == true)
            #expect(try report(engine, sees: false).seesEverything == false)
            // Nothing is known of the account.
            #expect(try report(engine, sees: nil).seesEverything == false)
        }
        #expect(try report(.postgres, sees: false).seesEverything == nil)
        #expect(try report(.sqlite, sees: nil).seesEverything == nil)

        #expect(try report(.postgres, sees: true).schemas == nil)
        #expect(try report(.postgres, sees: true, schemas: ["shop"]).schemas == ["shop"])
        // The database of the connection, which nobody chose.
        #expect(try report(.mysql, sees: true, schemas: ["shop"]).schemas == nil)
        #expect(try report(.mysql, sees: true, schemas: ["shop", "archive"]).schemas == ["archive", "shop"])

        let without = try report(.sqlserver, sees: false, []), some = try report(.sqlserver, sees: false)
        #expect(without.isWithoutTables && without.ran.isEmpty && without.items.isEmpty)
        #expect(!some.isWithoutTables && !some.ran.isEmpty)
    }

    @Test func storedReportKnowsTheRightsOfTheAccount() throws {
        let store = try BerryStore(path: ":memory:"), profile = UUID()
        let facts = CatalogFacts(database: "shop", collation: nil, seesEverything: false, version: "8.4.13")
        try Compared.record([Self.withoutKey("logs", in: "shop")], of: profile, at: Self.readAt, facts: facts, in: store)
        let report = try FindingsReport.stored(store, profileID: profile, driver: .mysql, place: nil, answers: [], dialect: nil)
        #expect(report.seesEverything == false && report.schemas == nil && !report.isWithoutTables)
        #expect(report.items.map(\.finding.check) == [.noPrimaryKey])
    }

    // MARK: Order, and what comes later

    @Test func largestTableWithoutAKeyIsFirst() throws {
        let rows = [try Self.row("a", size: nil), try Self.row("b", size: 1), try Self.row("c", size: 9), try Self.row("d", size: 1)]
        let report = try Self.once(["d", "c", "b", "a"].map { Self.withoutKey($0) }, rows)
        #expect(report.items.map(\.finding.table.name) == ["c", "b", "d", "a"])
    }

    @Test func likelyRelationshipsCanComeLater() throws {
        let snapshot = Compared.snapshot(.postgres, [
            Compared.table("customers", [Compared.column("id", key: true)]),
            Compared.table("orders", [Compared.column("customer_id")]),
        ])
        let first = try CheckedSchema(snapshot, rows: [], gaps: nil, dialect: nil, isWhole: false)
        let early = first.report(answers: [])
        #expect(early.pending == [.likelyRelationship] && !early.ran.contains(.likelyRelationship))
        #expect(early.items.map(\.finding.check) == [.noPrimaryKey] && !early.gaps.contains { $0.check == .likelyRelationship })
        let whole = try first.withLikelyRelationships().report(answers: [])
        let atOnce = try CheckedSchema(snapshot, rows: [], gaps: nil, dialect: nil).report(answers: [])
        for report in [whole, atOnce] {
            #expect(report.pending.isEmpty && report.ran.contains(.likelyRelationship))
            #expect(report.items.map(\.finding.check) == [.noPrimaryKey, .likelyRelationship])
        }
    }

    // MARK: Relationships that a person decided

    private static func decided(_ entries: [SchemaAnnotation]) throws -> FindingsReport {
        try once([
            Compared.table("customers", [Compared.column("id", key: true)]),
            Compared.table("orders", [Compared.column("id", key: true), Compared.column("customer_id")]),
        ], answers: entries)
    }

    private static func decision(_ isConfirmed: Bool, _ target: String = "public.customers (id)") -> SchemaAnnotation {
        Annotated.entry(
            target, at: Annotated.place("orders", "customer_id"), field: isConfirmed ? .refersTo : .refersNotTo,
            state: isConfirmed ? .confirmed : .dismissed
        )
    }

    @Test func aDecisionClosesTheFindingAndIsListed() throws {
        let open = try Self.decided([])
        #expect(open.items.map(\.finding.check) == [.likelyRelationship] && open.decided == 0 && open.relationships?.standing.isEmpty == true)
        for isConfirmed in [true, false] {
            let entry = Self.decision(isConfirmed), report = try Self.decided([entry])
            #expect(report.items.isEmpty && report.decided == 1 && report.relationships?.unsettled.isEmpty == true)
            let standing = report.relationships?.standing ?? []
            #expect(standing.map(\.entry) == [entry] && standing.map(\.isConfirmed) == [isConfirmed])
            // The check ran all the same. Nobody counted the rows of what is
            // confirmed.
            #expect(report.ran == open.ran.filter { !isConfirmed || $0 != .rowsWithoutParent })
        }
    }

    /// The text is the last copy of what somebody wrote.
    @Test func aTextAboutADecidedOneStaysInSight() throws {
        let place = Annotated.place("orders", "customer_id")
        let text = Annotated.answer("Since the import of 2019", to: .likelyRelationship, at: place)
        let report = try Self.decided([text, Self.decision(false)])
        #expect(report.items.map(\.state) == [.answered] && report.items.map { $0.answer?.entry } == [text])
        #expect(report.items.map { $0.decision?.isConfirmed } == [false] && report.decided == 0 && report.noLongerFound.isEmpty)
        // Nobody stands behind a suggestion.
        let suggested = Annotated.answer("Perhaps", to: .likelyRelationship, at: place, state: .suggested)
        let other = try Self.decided([suggested, Self.decision(true)])
        #expect(other.items.isEmpty && other.decided == 1 && other.noLongerFound.isEmpty)
    }

    @Test func whatDoesNotCountIsInTheReport() throws {
        let both = try Self.decided([Self.decision(true), Self.decision(false)])
        #expect(both.relationships?.unsettled.map(\.problem) == [.contradicted] && both.relationships?.standing.isEmpty == true)
        #expect(both.items.map(\.state) == [.open] && both.decided == 0)
        let gone = try Self.decided([Self.decision(true, "public.clients (id)")])
        #expect(gone.relationships?.unsettled.map(\.problem) == [.noTarget] && gone.items.map(\.state) == [.open])
    }

    // MARK: Two ways to read

    @Test func storedAndFreshReadingsAgree() throws {
        let store = try BerryStore(path: ":memory:"), profile = UUID()
        let index = TableRules.Index(name: "orders_note", method: "btree", isUnique: false, parts: [.init("note")])
        var twice = index
        twice.name = "orders_note_again"
        let objects = [
            Compared.table("customers", [Compared.column("id", key: true)]), Self.withoutKey("logs"),
            Compared.table(
                "orders", [Compared.column("id", key: true), Compared.column("customer_id"), Compared.column("note", "text")],
                rules: TableRules(indexes: [index, twice], foreignKeys: [Compared.key(to: "customers")])
            ),
        ]
        #expect(throws: RecordedSchemaReader.Refusal.nothingRecorded) {
            try FindingsReport.stored(store, profileID: profile, driver: .postgres, place: nil, answers: [], dialect: nil)
        }
        try Compared.record(objects, of: profile, at: Self.readAt, in: store)
        try store.recordRecommendationFeedback(RecommendationFeedbackRecord(
            profileID: profile, insightID: "schema.missing_pk.logs", action: .dismissed, ts: Self.readAt
        ))
        let stored = try FindingsReport.stored(
            store, profileID: profile, driver: .postgres, place: nil, answers: [],
            measurements: Measurements(store: store, profileID: profile, catalog: nil, placeFingerprint: "here"), dialect: nil
        )
        let fresh = try Self.once(objects)
        #expect(stored.items.map(\.finding.id) == fresh.items.map(\.finding.id) && stored.ran == fresh.ran && stored.gaps == fresh.gaps)
        #expect(stored.items.map(\.finding.mark) == fresh.items.map(\.finding.mark))
        #expect(stored.items.map(\.finding.check) == [.noPrimaryKey, .indexRepeated, .foreignKeyUnindexed])
        #expect(stored.items.map(\.state) == [.setAside, .open, .open] && stored.schemaReadAt == Self.readAt)
        #expect(stored.statisticsReadAt == nil && stored.sizes == nil)
        #expect(fresh.isOneReading && !stored.isOneReading)
    }

    /// From what the server counted to what a person is told. The connection
    /// is then edited to lead to another server, of which nothing is known.
    @Test func storedNumbersAreToldOfTheirServerAlone() throws {
        let store = try BerryStore(path: ":memory:"), profile = UUID()
        func connection(_ host: String) -> ConnectionProfile {
            ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: host, database: "shop")
        }
        try store.save(connection("db.example.com"))
        let index = TableRules.Index(name: "orders_note", method: "btree", isUnique: false, parts: [.init("note")])
        let orders = Compared.table(
            "orders", [Compared.column("id", key: true), Compared.column("note", "text")], rules: TableRules(indexes: [index])
        )
        try Compared.record([orders], of: profile, at: Self.readAt, in: store)

        let key = SchemaKeyUse(column: "id", type: "integer", last: 1_980_000_000, first: 1, limit: 2_147_483_647, isCycling: false)
        let counters = SchemaIndexCounters(idxScan: 0, countsSince: Int64(Self.readAt.timeIntervalSince1970) - 86_400, oid: 7)
        let indexes = String(decoding: try JSONEncoder().encode(["orders_note": counters]), as: UTF8.self)
        let refused = FindingGap(check: .upkeepBehind, reason: .tookTooLong)
        let gaps = String(decoding: try JSONEncoder().encode([refused]), as: UTF8.self)
        let place = connection("db.example.com").placeFingerprint(database: "shop")
        for (day, size) in [(0, 100), (36, 200)] as [(Double, Int64)] {
            let time = Self.readAt + day * 86_400
            try store.replaceSchemaStats(profileID: profile, place: place, rows: [
                SchemaStatsRecord(
                    profileID: profile, database: "public", name: "orders", rows: 10, sizeBytes: size * 1_048_576, indexStats: indexes,
                    updatedAt: time, health: SchemaTableHealth(keys: [key])
                ),
            ], countedAt: time, gaps: gaps)
        }

        func report(_ place: String) throws -> FindingsReport {
            try FindingsReport.stored(store, profileID: profile, driver: .postgres, place: place, answers: [], dialect: nil)
        }
        func numbers(_ report: FindingsReport) -> [Finding] {
            report.items.map(\.finding).filter { Self.numberChecks.contains($0.check) }
        }
        let here = try report(place)
        #expect(numbers(here).map(\.check) == [.keyNearLimit, .indexIdle])
        #expect(numbers(here).first?.usedPercent == 92)
        // Without the readings before, both would be unknown.
        #expect(numbers(here).last?.place.column == "orders_note" && here.waiting == nil)
        #expect(here.sizes?.grown.map(\.table.name) == ["orders"] && here.sizes?.isGrowthKnown == true)
        #expect(here.gaps.contains(refused) && here.statisticsReadAt == Self.readAt + 36 * 86_400)

        try store.save(connection("other.example.com"))
        let elsewhere = try report(connection("other.example.com").placeFingerprint(database: "shop"))
        #expect(numbers(elsewhere).isEmpty && elsewhere.waiting == nil)
        for check in Self.numberChecks {
            #expect(elsewhere.gaps.filter { $0.check == check } == [FindingGap(check: check, reason: .notGiven)], "\(check.rawValue)")
        }
        #expect(elsewhere.sizes == nil && elsewhere.statisticsReadAt == nil && elsewhere.schemaReadAt == here.schemaReadAt)
        // Edited while a window is open to the first one.
        #expect(try numbers(report(place)).count == 2)
    }
}
