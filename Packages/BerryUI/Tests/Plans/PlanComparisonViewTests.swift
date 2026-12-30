import BerryDriverKit
import BerryDriverTestKit
import BerryGraph
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Plans that are saved, opened again and compared, without a server.
@MainActor
@Suite("Comparing plans in the app")
struct PlanComparisonViewTests {
    private static let sql = "SELECT s.name, o.total FROM orders o CROSS JOIN small_table s WHERE o.customer_id = 5 ORDER BY o.total"

    /// The join of a small table with the orders of one customer, whose rows
    /// are found by `scan`.
    private func document(_ scan: String, cost: Double, milliseconds: Double? = nil) -> String {
        func step(_ type: String, _ rest: String, cost: Double, rows: Int, below: [String] = []) -> String {
            let measured = milliseconds.map {
                ", \"Actual Startup Time\": 0.01, \"Actual Total Time\": \($0 * cost / 3_000), \"Actual Rows\": \(rows), \"Actual Loops\": 1"
            } ?? ""
            let plans = below.isEmpty ? "" : ", \"Plans\": [\(below.joined(separator: ", "))]"
            return """
                {"Node Type": "\(type)", "Startup Cost": 0.00, "Total Cost": \(cost), "Plan Rows": \(rows), "Plan Width": 40\(rest)\(measured)\(plans)}
                """
        }
        let index = scan == "Index Scan" ? ", \"Index Name\": \"orders_customer_id\", \"Index Cond\": \"(customer_id = 5)\"" : ", \"Filter\": \"(customer_id = 5)\""
        let orders = step(
            scan, ", \"Parent Relationship\": \"Outer\", \"Relation Name\": \"orders\", \"Schema\": \"shop\", \"Alias\": \"o\"" + index,
            cost: cost, rows: 50
        )
        let small = step(
            "Seq Scan", ", \"Parent Relationship\": \"Inner\", \"Relation Name\": \"small_table\", \"Schema\": \"shop\", \"Alias\": \"s\"",
            cost: 1.4, rows: 40
        )
        let join = step("Nested Loop", ", \"Parent Relationship\": \"Outer\", \"Join Type\": \"Inner\"", cost: cost + 30, rows: 2_000, below: [orders, small])
        let sort = step("Sort", ", \"Sort Key\": [\"o.total\"]", cost: cost + 40, rows: 2_000, below: [join])
        let times = milliseconds.map { ", \"Planning Time\": 0.2, \"Execution Time\": \($0)" } ?? ""
        return "[{\"Plan\": \(sort)\(times)}]"
    }

    private func plan(
        _ scan: String = "Seq Scan", cost: Double = 2_900, milliseconds: Double? = nil, statement: String? = sql, at second: Double? = 0
    ) -> KeptPlan {
        KeptPlan(
            RawPlan(
                format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")],
                rows: [[.json(document(scan, cost: cost, milliseconds: milliseconds))]]
            ),
            engine: .postgres, statement: statement, serverVersion: "16.4", database: "shop",
            takenAt: second.map { Date(timeIntervalSince1970: 1_790_000_000 + $0) }
        )
    }

    private func reading(_ before: KeptPlan, _ after: KeptPlan) async throws -> PlanComparisonReading {
        try await reading(ComparedPlan(plan: before, place: .tab("Query 1")), ComparedPlan(plan: after, place: .shown))
    }

    private func reading(_ before: ComparedPlan, _ after: ComparedPlan) async throws -> PlanComparisonReading {
        try await PlanComparisonReading.make(before, after, objects: [])
    }

    // MARK: Words

    @Test func anIndexIsMarkedAsTheChange() async throws {
        let reading = try await self.reading(plan(), plan("Index Scan", cost: 180, at: 60))
        #expect(reading.comparison.rows.map(\.change) == [.same, .same, .replaced, .same])
        let verdict = PlanComparisonText().verdict(reading.comparison)
        #expect(verdict.title == "93% lower cost")
        #expect(verdict.detail?.hasSuffix("The steps differ.") == true)
        #expect(!reading.statementsDiffer && !reading.namesNoStatement)
        #expect(reading.tables.map(\.name) == ["orders", "small_table"])
        let source = PlanComparisonText().source(reading.before.source, isMeasured: false)
        #expect(source.contains(" · shop · PostgreSQL 16.4 · Estimated, not run"))
    }

    /// In the window of the saved plans and beside another plan.
    @Test func aPlanInPlaceOfAWriteKeepsItsLabel() {
        let label = L("Plan of the SELECT only")
        var kept = plan()
        #expect(PlanResult(kept, statement: Self.sql, connectionName: "shop").differencesFromRun.isEmpty)
        kept.standsForWrite = true
        var opened = PlanResult(kept, statement: Self.sql, connectionName: "shop")
        #expect(opened.differencesFromRun == [label] && opened.substituteNotice == nil)
        opened.reading = .unreadable(isTooLarge: false)
        #expect(opened.substituteNotice != nil)
        let source = PlanComparisonText().source(ComparedPlan(plan: kept, place: .shown), isMeasured: false)
        #expect(source.hasSuffix(label), "\(source)")
    }

    @Test func whatTheTopLineSays() {
        func title(_ total: PlanComparison.Total, _ change: PlanComparison.Change = .same) -> String {
            PlanComparisonText().verdict(PlanComparison(rows: [.init(before: 0, after: 0, change: change)], total: total)).title
        }
        #expect(title(.time(before: 100, after: 110)) == "No meaningful change")
        #expect(title(.time(before: 100, after: 110), .replaced) == "The steps differ.")
        #expect(title(.time(before: 100, after: 25)) == "75% faster")
        #expect(title(.time(before: 100, after: 150)) == "50% slower")
        #expect(title(.time(before: 100, after: 1_200)) == "12 times slower")
        #expect(title(.cost(before: 100, after: 1_200)) == "12 times higher cost")
        #expect(title(.estimatedAndMeasured) == "Both plans have the same steps.")
    }

    @Test func anEstimateAndAMeasurementSayWhyThereIsNoDifference() async throws {
        let reading = try await self.reading(plan(), plan(milliseconds: 20))
        let verdict = PlanComparisonText().verdict(reading.comparison)
        #expect(verdict.title == "Both plans have the same steps.")
        #expect(verdict.detail?.contains("An estimate has no times") == true)
    }

    @Test func theSentencesInBothLanguages() throws {
        let english = PlanComparisonText(bundle: try PlanPicture.bundle("en"))
        let vietnamese = PlanComparisonText(bundle: try PlanPicture.bundle("vi"))
        let totals: [PlanComparison.Total] = [
            .time(before: 1, after: 9), .time(before: 9, after: 1), .time(before: 9, after: 9), .cost(before: 1, after: 9),
            .cost(before: 9, after: 1), .estimatedAndMeasured, .unknown,
        ]
        for total in totals {
            for change in [PlanComparison.Change.same, .replaced] {
                let comparison = PlanComparison(rows: [.init(before: 0, after: 0, change: change)], total: total)
                let first = english.verdict(comparison), second = vietnamese.verdict(comparison)
                #expect(first.title != second.title && first.detail != second.detail, "\(total)")
            }
        }
        for problem in [
            PlanComparisonReading.Problem.engines("PostgreSQL", "MySQL"), .tooLarge, .plan(.shown, .damaged), .plan(.shown, .unknownFile),
            .plan(.shown, .tooLarge), .plan(.shown, .noSteps), .plan(.shown, .missing),
        ] {
            #expect(english.problem(problem).title != vietnamese.problem(problem).title)
        }
        for change in [PlanComparison.Change.added, .removed, .replaced, .rowLimit] { #expect(english.label(change) != vietnamese.label(change)) }
    }

    // MARK: What cannot be compared as it is

    @Test func otherEnginesAndDamagedPlansAreRefused() async throws {
        let mysql = KeptPlan(plan().raw, engine: .mysql, statement: Self.sql)
        await #expect(throws: PlanComparisonReading.Problem.engines("PostgreSQL", "MySQL")) { try await reading(plan(), mysql) }
        let damaged = KeptPlan(
            RawPlan(format: .postgresJSON, columns: [ColumnMeta(name: "p", declaredType: "")], rows: [[.text("[{")]]), engine: .postgres,
            statement: Self.sql
        )
        await #expect(throws: PlanComparisonReading.Problem.plan(.tab("Query 1"), .damaged)) { try await reading(damaged, plan()) }
    }

    @Test func otherStatementsAreToldApart() async throws {
        #expect(try await reading(plan(statement: "SELECT 1"), plan()).statementsDiffer)
        #expect(try await !reading(plan(statement: Self.sql.replacingOccurrences(of: " ", with: "\n")), plan()).statementsDiffer)
        let file = try await reading(plan(statement: nil), plan())
        #expect(!file.statementsDiffer && file.namesNoStatement)
    }

    @Test func theOlderPlanComesFirst() {
        func compared(_ second: Double?) -> ComparedPlan { ComparedPlan(plan: plan(at: second), place: .shown) }
        #expect(PlanComparisonView.isBefore(compared(1), compared(2)) && !PlanComparisonView.isBefore(compared(2), compared(1)))
        #expect(PlanComparisonView.isBefore(compared(nil), compared(1)))
    }

    @Test func aFileThatIsNoPlan() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{\"a\": 1}".utf8).write(to: file)
        #expect(throws: KeptPlan.Problem.unknownFile) { try PlanLibrary.open(file) }
        try Data(document("Seq Scan", cost: 9).utf8).write(to: file)
        #expect(try PlanLibrary.open(file).place == .file(file.lastPathComponent))
        #expect(throws: KeptPlan.Problem.damaged) { try PlanLibrary.open(file.appendingPathExtension("none")) }
    }

    // MARK: Saves

    private func library(_ store: BerryStore?, _ profileID: UUID? = UUID()) -> PlanLibrary {
        PlanLibrary(store: store, profileID: profileID)
    }

    @Test func aPlanThatNeverRanIsSavedAndFoundAgain() throws {
        let library = self.library(try BerryStore(path: ":memory:"))
        #expect(library.save(plan(), isMeasured: false, milliseconds: nil, note: "before") == .saved(comparison: nil, plan: .estimated))
        #expect(library.save(plan(milliseconds: 20, at: 5), isMeasured: true, milliseconds: 20, note: nil) == .saved(comparison: nil, plan: .actual))
        let saves = library.saves(of: plan("Index Scan"))
        #expect(saves.map(\.note) == [nil, "before"] && saves.map(\.durationMS) == [20, 0])
        #expect(saves.map(\.isPlanOnly) == [true, true])
        #expect(try library.load(saves[1]).plan == plan())
        #expect(PlanComparisonText().save(saves[0]).hasSuffix(" · Measured · 20 ms"))
        #expect(PlanComparisonText().save(saves[1]).hasSuffix(" · Estimated · before"))
        #expect(saves.map(\.databaseName) == ["shop", "shop"] && saves.map(\.isDatabaseKnown) == [true, true])
        #expect(PlanComparisonText().save(saves[1]).contains(" · shop · "))
        var unnamed = saves[1]
        (unnamed.databaseName, unnamed.isDatabaseKnown) = (nil, nil)
        #expect(PlanComparisonText().save(unnamed).contains(" · Database not recorded · "))
        #expect(!PlanComparisonText().save(unnamed, hasDatabases: false).contains("not recorded"))
        #expect(library.saves(of: plan(statement: "SELECT 1")).isEmpty)
        // Of another connection.
        #expect(self.library(library.store).saves(of: plan()).isEmpty)
    }

    /// A save of an earlier version does not name its database.
    @Test func theListMissesADatabaseOnlyWhereTheEngineHasThem() throws {
        let store = try BerryStore(path: ":memory:")
        for driverID in ["sqlite", "mysql"] {
            let profile = ConnectionProfile(driverID: driverID, name: driverID)
            try store.save(profile)
            try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
                profileID: profile.id, queryHash: driverID, sql: Self.sql, ts: Date(timeIntervalSince1970: 1_766_400_000),
                durationMS: 0, planKind: .estimated, keptPlan: "{}", isPlanOnly: true
            ))
        }
        let model = SavedPlansModel(openStore: { store })
        model.load()
        let missing: [String] = model.records.map { model.line(of: $0) }.filter { $0.contains("Database not recorded") }
        #expect(model.records.count == 2 && missing.count == 1)
        #expect(missing.first?.hasPrefix("mysql · ") == true)
    }

    @Test func whatIsNotSaved() throws {
        let store = try BerryStore(path: ":memory:")
        func outcome(_ library: PlanLibrary, _ plan: KeptPlan) -> ReplaySaveOutcome {
            library.save(plan, isMeasured: false, milliseconds: nil, note: nil)
        }
        #expect(outcome(library(nil), plan()) == .notSaved(.noStore))
        #expect(outcome(library(store, nil), plan()) == .notSaved(.noProfile))
        #expect(outcome(library(store), plan(statement: "ALTER ROLE app PASSWORD 'hunter2'")) == .notSaved(.password))
        #expect(
            library(store).save(plan(), isMeasured: true, milliseconds: 2, note: nil, holdsParameterValues: true)
                == .notSaved(.parameterValues)
        )
        var unlicensed = library(store)
        unlicensed.maySave = false
        #expect(outcome(unlicensed, plan()) == .notSaved(.featureUnavailable))
        #expect(try store.savedPlans().isEmpty)
    }

    @Test func aSaveWithoutItsPlanSaysSo() async throws {
        let store = try BerryStore(path: ":memory:")
        let save = QueryReplaySnapshotRecord(
            profileID: UUID(), queryHash: "x", sql: Self.sql, ts: Date(timeIntervalSince1970: 1), durationMS: 0, note: "before", isPlanOnly: true
        )
        try store.saveQueryReplaySnapshot(save)
        let model = SavedPlansModel(openStore: { store })
        model.load()
        #expect(model.records.map(\.note) == ["before"])

        model.selectedID = save.id
        await model.reading?.value
        guard case .failure(let problem) = model.shown?.content else {
            Issue.record("a plan was opened")
            return
        }
        #expect(problem == .missing)
        #expect(PlanComparisonText.problem(problem) == "This plan is no longer kept.")

        model.toDelete = save.id
        model.delete()
        #expect(model.records.isEmpty && model.shown == nil)
    }

    /// Opened from the file of the store again, as after a restart.
    @Test func savesOutliveTheAppAndCanBeDeleted() async throws {
        let path = NSTemporaryDirectory() + "berry-plans-\(UUID().uuidString).sqlite"
        let library = self.library(try BerryStore(path: path))
        _ = library.save(plan(), isMeasured: false, milliseconds: nil, note: "before")
        let damaged = QueryReplaySnapshotRecord(
            profileID: UUID(), queryHash: "x", sql: "SELECT 2", ts: Date(timeIntervalSince1970: 1), durationMS: 1, keptPlan: "{\"engine\""
        )
        try library.store?.saveQueryReplaySnapshot(damaged)

        let model = SavedPlansModel { try BerryStore(path: path) }
        model.load()
        #expect(model.records.map(\.note) == ["before", nil] && model.failure == nil)
        #expect(model.connection(of: model.records[0]) == "Deleted connection")

        model.selectedID = damaged.id
        await model.reading?.value
        guard case .failure(.damaged) = model.shown?.content else {
            Issue.record("a damaged plan was opened")
            return
        }
        model.selectedID = model.records[0].id
        await model.reading?.value
        let opened = try #require(try model.shown?.content?.get())
        #expect(opened.plan == plan() && opened.buffer.planDocument != nil)
        guard case .plan = opened.result.reading else {
            Issue.record("the plan was not read")
            return
        }

        model.keep(note: "  after ", of: model.records[0].id)
        model.toDelete = damaged.id
        model.delete()
        #expect(try BerryStore(path: path).savedPlans().map(\.note) == ["after"])
        model.toDelete = model.selectedID
        model.delete()
        #expect(model.records.isEmpty && model.shown == nil)
    }

    /// The plan of a run is of the text that was sent, with the limit of the
    /// tab, and the save is found by the text in the tab.
    @Test func savedRunsWithARowLimitAreOfOneQuery() throws {
        let library = self.library(try BerryStore(path: ":memory:"))
        for second in [0.0, 60] {
            var sent = plan(milliseconds: 20, at: second)
            sent.addedRowLimit = 500
            let stored: String = try #require(sent.stored)
            try library.store?.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
                profileID: #require(library.profileID), queryHash: QueryReplayRecord.hash(of: Self.sql), sql: Self.sql,
                ts: #require(sent.takenAt), durationMS: 20, planKind: .actual, keptPlan: stored
            ))
        }
        let saves = library.saves(of: plan())
        #expect(saves.count == 2)
        #expect(try library.saves(of: library.load(saves[0]).plan) == saves)
    }

    /// The plan of a run has the limit that the tab adds, and Explain has none.
    @Test func onlyTheRowLimitDiffers() async throws {
        let inner = document("Seq Scan", cost: 2_900).dropFirst("[{\"Plan\": ".count).dropLast("}]".count)
        let raw = RawPlan(
            format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")],
            rows: [[.json("""
                [{"Plan": {"Node Type": "Limit", "Startup Cost": 0, "Total Cost": 50, "Plan Rows": 500, "Plan Width": 40, "Plans": [\(inner)]}}]
                """)]]
        )
        let limited = KeptPlan(raw, engine: .postgres, statement: Self.sql, addedRowLimit: 500)
        let reading = try await self.reading(limited, plan())
        #expect(reading.comparison.rows.map(\.change) == [.rowLimit, .same, .same, .same, .same])
        #expect(reading.comparison.hasSameSteps && !reading.statementsDiffer)
        let words = PlanComparisonText()
        #expect(try words.rowLimits(#require(reading.rowLimits)) ==
            "One of the plans has the limit of 500 rows that running the query adds. The other has no limit.")
        #expect(try await self.reading(plan(), limited).comparison.rows.map(\.change) == [.rowLimit, .same, .same, .same, .same])
        #expect(try await self.reading(limited, limited).rowLimits == nil)
        var other = limited
        other.addedRowLimit = 1_000
        let limits = try #require(try await self.reading(limited, other).rowLimits)
        #expect(words.rowLimits(limits) == "The row limit differs: 500 rows before, \(1_000.formatted()) rows after.")
        if ViewSnapshot.folder != nil {
            try await ViewSnapshot.write(
                "compare-row-limit", size: NSSize(width: 900, height: 420), settle: .milliseconds(600),
                PlanComparisonView(
                    request: PlanComparisonRequest(
                        shown: ComparedPlan(plan: plan(), place: .shown), other: .success(ComparedPlan(plan: limited, place: .tab("Query 1"))),
                        otherPlace: .tab("Query 1")
                    ), library: library(nil)
                )
            )
        }
    }

    @Test func aSpokenLineHasItsNumbersAndItsIndex() async throws {
        let reading = try await self.reading(plan(), plan("Index Scan", cost: 180, at: 60))
        let line = PlanComparisonText().spoken(reading.comparison.rows[2], in: reading)
        #expect(line.hasPrefix("Replaced. Before: ") && line.contains("After: "))
        #expect(line.contains("orders_customer_id") && line.contains("Rows 50, Cost \(PlanNumberText.cost(180))"), "\(line)")
    }

    /// The checks before the first save and between the two see `orders`
    /// without an index and then with one.
    private func recordAnIndex(in store: BerryStore, _ profileID: UUID) throws {
        for (second, indexes) in [(-60.0, []), (40_000, [IndexInfo(name: "orders_customer_id", isUnique: false, columns: ["customer_id"])])] {
            let now = Date(timeIntervalSince1970: 1_790_000_000 + second)
            let id = ColumnInfo(name: "customer_id", declaredType: "int", isNullable: true, defaultValue: nil, isPrimaryKey: false)
            let detail = TableDetail(ref: TableRef(database: "shop", name: "orders"), columns: [id], indexes: indexes, foreignKeys: [])
            let definition = SchemaDefinition(detail: detail)
            let listed = SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: nil)
            let listing = try store.applySchemaListing(profileID: profileID, objects: [listed], relations: nil, now: now)
            let write = SchemaDetailWrite(
                database: "shop", name: "orders", kind: "table", fingerprint: nil, definitionHash: definition.hash,
                definition: try definition.json(), columnText: definition.columnText, indexText: definition.indexText
            )
            _ = try store.applySchemaDetails(profileID: profileID, details: [write], now: now, changeID: listing.changeID)
            try store.updateSchemaGraphState(profileID: profileID) { $0.lastCheckedAt = now }
        }
    }

    /// Two saves of the same query with an index created between them.
    private func savesAroundAnIndex(_ library: PlanLibrary) throws -> (before: ComparedPlan, after: ComparedPlan) {
        try recordAnIndex(in: #require(library.store), #require(library.profileID))
        _ = library.save(plan(milliseconds: 186), isMeasured: true, milliseconds: 186, note: "before the index")
        _ = library.save(plan("Index Scan", cost: 180, milliseconds: 4.2, at: 90_000), isMeasured: true, milliseconds: 4.2, note: nil)
        let saves = library.saves(of: plan())
        return (try library.load(#require(saves.last)), try library.load(#require(saves.first)))
    }

    @Test func whatChangedInTheSchemaBetweenTwoSaves() async throws {
        let library = self.library(try BerryStore(path: ":memory:"))
        let saves = try savesAroundAnIndex(library)
        let tables = try await self.reading(saves.before, saves.after).tables
        let changes = try #require(await library.schemaChanges(between: saves.before, and: saves.after, tables: tables))
        #expect(changes.isWhole && changes.entries.map(\.name) == ["orders"])
        let shown = ComparedPlan(plan: saves.after.plan, place: .shown)
        let unsaved = await library.schemaChanges(between: saves.before, and: shown, tables: tables)
        #expect(unsaved?.entries == nil)
    }

    /// Tables of the same names are in another database too.
    @Test func theSchemaHistoryIsOfTheConnectionsOwnDatabase() async throws {
        for (own, user, recorded, isShown) in [
            ("shop", "ada", "shop", true), ("live", "ada", "shop", false),
            // Saved without a name: the server takes the user's.
            (nil, "shop", "shop", true), (nil, "ada", "shop", false),
            // The plan of an earlier version, which left the name out too.
            (nil, "ada", nil, true), ("shop", "ada", nil, false),
        ] as [(String?, String, String?, Bool)] {
            let store = try BerryStore(path: ":memory:")
            let profile = ConnectionProfile(driverID: "postgres", name: "Shop", username: user, database: own)
            try store.save(profile)
            let library = self.library(store, profile.id)
            var saves = try savesAroundAnIndex(library)
            saves.before.plan.database = recorded
            saves.after.plan.database = recorded
            let tables = try await self.reading(saves.before, saves.after).tables
            let changes = await library.schemaChanges(between: saves.before, and: saves.after, tables: tables)
            #expect((changes != nil) == isShown, "\(own ?? "-"), \(user), \(recorded ?? "-")")
        }
    }

    @Test func aPlanNamesTheDatabaseItWasMadeIn() throws {
        func database(_ driver: DriverID, saved: String?, announced: String? = nil) throws -> String? {
            let connection = RecordedConnection(matching: .contains)
            connection.announceDatabase(announced)
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false,
                config: ConnectionConfig(driver: driver, name: "Shop", username: "ada", database: saved),
                connection: connection, capabilities: Capabilities(), dialect: TestSQLDialect(),
                driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
            )
            return try #require(KeptPlan(plan().raw, of: Self.sql, on: session, version: nil, takenAt: Date())).database
        }
        #expect(try database(.postgres, saved: "shop") == "shop")
        #expect(try database(.postgres, saved: nil) == "ada")
        #expect(try database(.mysql, saved: "shop", announced: "archive") == "archive")
        // Not the saved one, which the connection can have left.
        #expect(try database(.mysql, saved: "shop") == nil)
    }

    // MARK: In an editor tab

    /// The version is asked for beside the session, once the plan is there.
    @Test func aPlanInATabCanBeSavedAndCompared() async throws {
        let main = RecordedConnection(matching: .contains)
        let side = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(document("Seq Scan", cost: 9))]]),
            .rows("SHOW server_version", columns: ["server_version"], rows: [[.text("16.4")]]),
        ])
        let plans = SplitPlans(main: main, side: side)
        let tab = EditorDocument(title: "Query 1", text: Self.sql)
        tab.explain(on: plans.session, through: plans.router)
        try await until { await tab.results.last?.plan?.kept?.serverVersion != nil }
        let kept = try #require(tab.results.last?.plan?.kept)
        #expect(kept.serverVersion == "16.4" && kept.database == "shop" && kept.statement == Self.sql && kept.takenAt != nil)
        // Told of the statement, not of the EXPLAIN that was sent for it.
        #expect(tab.results.last?.plan?.canBeMeasured == true)
        #expect(try kept.read().graph.steps.count == 4)
        #expect(!main.statements.contains("SHOW server_version"))
        await plans.router.closeAll()
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let store = try BerryStore(path: ":memory:"), library = self.library(store)
        let saves = try savesAroundAnIndex(library), saved = saves.before
        let after = ComparedPlan(plan: plan("Index Scan", cost: 180, milliseconds: 4.2, at: 90_000), place: .shown)
        func write(_ name: String, _ shown: ComparedPlan, _ other: Result<ComparedPlan, KeptPlan.Problem>, width: CGFloat = 1_040) async throws {
            let request = PlanComparisonRequest(shown: shown, other: other, otherPlace: .file("plan.json"))
            try await ViewSnapshot.write(
                "compare-\(name)", size: NSSize(width: width, height: 460), settle: .milliseconds(600),
                PlanComparisonView(request: request, library: library)
            )
        }
        try await write("index", after, .success(saved))
        try await write("index-narrow", after, .success(saved), width: 720)
        try await write("other-statement", after, .success(ComparedPlan(plan: plan(statement: "SELECT * FROM orders"), place: .tab("Query 2"))))
        try await write("same", after, .success(ComparedPlan(
            plan: plan("Index Scan", cost: 180, milliseconds: 4.5, at: 80_000), place: .file("plan.json")
        )))
        try await write("schema-changes", saves.after, .success(saved))
        try await write("damaged", after, .failure(.damaged))

        let record = try #require(library.saves(of: plan()).last)
        let model = SavedPlansModel { store }
        model.load()
        try await ViewSnapshot.write("saved-plans-list", size: NSSize(width: 1_100, height: 560), settle: .milliseconds(600), SavedPlansView(model: model))
        model.selectedID = record.id
        await model.reading?.value
        try await ViewSnapshot.write("saved-plans", size: NSSize(width: 1_100, height: 560), settle: .milliseconds(600), SavedPlansView(model: model))
        try await ViewSnapshot.write("replay-note", size: NSSize(width: 300, height: 170), ReplayNoteForm(note: .constant("")) {})
    }
}
