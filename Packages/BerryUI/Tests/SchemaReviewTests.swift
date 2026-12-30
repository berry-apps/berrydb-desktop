import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the review of a schema change says beside and below its statements.
@MainActor
@Suite("Notes of a schema review")
struct SchemaReviewTests {
    private static let orders = TableRef(database: "shop", name: "orders")
    private static let unique = PlannedStatement(
        sql: "CREATE UNIQUE INDEX u ON orders (code)",
        changes: [.createIndex(orders, IndexSpec(name: "u", columns: ["code"], isUnique: true))]
    )

    private func bundle(_ language: String) throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    private func made(
        _ statements: [PlannedStatement], on driver: DriverID = .postgres, version: String? = "16.4", facts: SchemaFacts = SchemaFacts(),
        check: @escaping @MainActor (RowRequirement, Int64?) async -> RowCheckResult = { _, _ in .noneFound },
        open: @escaping @MainActor (String) -> Void = { _ in }
    ) -> SchemaReviewDetails {
        SchemaReviewDetails(
            statements: statements, driver: driver, dialect: SQLiteDialect(),
            sources: .init(version: { version }, facts: { _, _ in facts }, reach: { _ in SchemaReach() }, check: check, open: open)
        )
    }

    @Test func theNotesComeWithTheirStatement() async {
        let details = made([Self.unique], facts: SchemaFacts(tables: [Self.orders: .init(rows: 12)], replicas: 0))
        // Before anything was read only what the statement itself needs is said.
        #expect(details.notes(at: 0).map(\.mark) == [.notChecked])
        await details.load()
        let notes = details.notes(at: 0)
        #expect(notes.map(\.mark) == [.measured, .notChecked])
        #expect(notes[0].text.contains("Blocks writes") && notes[0].text.contains("reads every row"))
        #expect(notes[1].text.hasPrefix("Can fail on existing rows"))
    }

    @Test func aNewerServerMakesTheRuleAnEstimate() async {
        let details = made([Self.unique], version: "23.1")
        await details.load()
        #expect(details.notes(at: 0).first?.mark == .estimated)
        let facts = SchemaReviewText.facts(SchemaFacts(), of: [Self.orders], on: details.server, ddl: .transactional)
        #expect(facts.contains { $0.mark == .estimated && $0.text.contains("newer than the manual") })
    }

    @Test func aCheckSaysThatRowsExistAndOpensThemElsewhere() async throws {
        var opened: [String] = []
        let details = made([Self.unique], check: { _, _ in .found }, open: { opened.append($0) })
        await details.load()
        await details.check()?.value
        let note = try #require(details.notes(at: 0).last)
        #expect(note.mark == .measured && note.text.hasSuffix("There are rows in the way."))
        let query = try #require(note.query)
        #expect(opened.isEmpty)
        details.open(query)
        #expect(opened == [query + ";"])
    }

    /// The task of a check that is no longer wanted ends at its next answer.
    @Test func aStoppedCheckLeavesNoResult() async {
        let gate = AsyncStream<Void>.makeStream()
        let details = made([Self.unique], check: { _, _ in
            for await _ in gate.stream { break }
            return .noneFound
        })
        let work = details.check()
        #expect(details.isChecking)
        #expect(details.check() == nil)
        details.stop()
        gate.continuation.finish()
        await work?.value
        #expect(!details.isChecking)
        #expect(details.results.isEmpty)
    }

    @MainActor
    private final class Log {
        var events: [String] = []
    }

    /// A row count that still reads a SQLite file would keep the copy of a
    /// table from being committed.
    @Test func whatStillReadsEndsBeforeTheStatementsRun() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE orders (code TEXT)"]) { fixture in
            let log = Log()
            let gate = HeldStatement()
            let sources = SchemaReviewDetails.Sources(
                version: { nil },
                facts: { _, _ in
                    log.events.append("reads")
                    await gate.hold("")
                    log.events.append("ended")
                    return SchemaFacts()
                },
                reach: { _ in SchemaReach() }, check: { _, _ in .noneFound }, open: { _ in }
            )
            let details = SchemaReviewDetails(
                statements: [Self.unique], driver: .sqlite, dialect: SQLiteDialect(), sources: sources
            )
            let model = ReviewChangesSheetModel(
                statements: [Self.unique], changesSchema: true, details: details, session: fixture.session
            ) { _ in
                log.events.append("runs")
                gate.release()
                return "refused"
            }
            let loading = Task { await details.load() }
            try await until { await details.isLoading }
            model.typedName = model.expectedName ?? ""
            await model.commit()?.value
            #expect(Array(log.events.prefix(3)) == ["reads", "ended", "runs"])
            #expect(model.error == "refused")
            // Nothing was changed, so the sheet goes on with its notes.
            try await until { await details.facts != nil }
            await loading.value
        }
    }

    /// The notes inform. What is asked before Commit stays with the gate.
    @Test func theNotesDecideNothing() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE orders (code TEXT)"]) { fixture in
            let details = made([Self.unique], check: { _, _ in .found })
            let plain = ReviewChangesSheetModel(statements: [Self.unique], changesSchema: true, session: fixture.session) { _ in nil }
            let noted = ReviewChangesSheetModel(
                statements: [Self.unique], changesSchema: true, details: details, session: fixture.session
            ) { _ in nil }
            await details.load()
            await details.check()?.value
            #expect(noted.level == plain.level)
            #expect(noted.canCommit == plain.canCommit)
            #expect(noted.warnings == plain.warnings)
        }
    }

    /// `a` goes with an index, a check and a view that only may use it, and
    /// is not removed as long as another view is there.
    private static let dropped = PlannedStatement(
        sql: "x",
        risks: [.columnUsed(RemovedColumnUses(table: orders, column: "a", dependents: [
            ColumnDependent(column: "a", kind: .index, name: "i", outcome: .removed),
            ColumnDependent(column: "a", kind: .constraint, name: "c", outcome: .removed),
            ColumnDependent(column: "a", kind: .other, name: "view v", outcome: .removed, isCertain: false),
            ColumnDependent(column: "a", kind: .other, name: "view w", outcome: .refused),
        ]))],
        changes: [.dropColumn(orders, ColumnSpec(name: "a", type: "int"))]
    )

    @Test func aRemovedColumnSaysWhatDoesNotComeBack() {
        let notes = SchemaReviewText.losses(in: Self.dropped)
        #expect(notes.count == 2)
        #expect(notes.first?.text.contains("\"a\"") == true)
        #expect(notes.last?.text.hasSuffix(": 2.") == true)
        #expect(SchemaReviewText.losses(in: PlannedStatement(sql: "x", changes: [.renameTable(Self.orders, to: "o")])).isEmpty)
        let removed = PlannedStatement(sql: "x", changes: [.dropTable(Self.orders, TableSpec(columns: []))])
        #expect(SchemaReviewText.losses(in: removed).first?.text.contains("\"orders\"") == true)
    }

    /// A type change of a SQLite table says how it is made, can be stopped
    /// while it runs, and leaves the table alone then.
    @Test func aCopyOfATableIsExplainedAndCanBeStopped() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE orders (code TEXT)", "INSERT INTO orders VALUES ('007')"]) { fixture in
            let original = try await TableDesign.load(TableRef(name: "orders"), from: fixture.session.introspector)
            var edited = original
            edited.columns[0].type = "INTEGER"
            let alteration = TableAlteration(original: original, edited: edited, driver: .sqlite)
            let planned = try alteration.plannedStatements(dialect: fixture.session.dialect)
            let copying = try #require(planned.firstIndex { $0.sql.hasPrefix("INSERT") })
            #expect(SchemaReviewText.copying(in: planned[0]).first?.text.hasPrefix("Only for this change") == true)
            #expect(SchemaReviewText.copying(in: planned[copying]).first?.text.contains("same number of rows") == true)
            #expect(SchemaReviewText.step(copying, of: planned).hasSuffix("Copying the rows…"))
            let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
            for statement in planned {
                let texts = SchemaReviewText.copying(in: statement, bundle: english)
                #expect(texts.isEmpty || texts != SchemaReviewText.copying(in: statement, bundle: vietnamese))
            }
            #expect(SchemaReviewText.step(copying, of: planned, bundle: english) != SchemaReviewText.step(copying, of: planned, bundle: vietnamese))

            let session = fixture.session
            let gate = AsyncStream<Void>.makeStream()
            let model = ReviewChangesSheetModel(
                statements: planned, changesSchema: true, session: session, step: { copying }
            ) { authorization in
                for await _ in gate.stream { break }
                do {
                    try await alteration.apply(on: session, authorization: authorization)
                    return nil
                } catch {
                    return "stopped"
                }
            }
            #expect(!model.canStop && model.stepText == nil)
            model.typedName = model.expectedName ?? ""
            let work = try #require(model.commit())
            #expect(model.canStop && model.stepText != nil)
            model.stop()
            #expect(model.isStopping)
            gate.continuation.finish()
            await work.value
            #expect(model.error != nil && !model.isStopping && !model.canStop)
            let after = try await TableDesign.load(TableRef(name: "orders"), from: session.introspector)
            #expect(after.columns.first?.type == "TEXT")
        }
    }

    /// In English a missing entry reads the same as a present one, so the
    /// texts are compared with the Vietnamese ones.
    @Test func everyTextIsTranslated() throws {
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        func expectTranslated(_ text: (Bundle) -> [String]) {
            for (one, other) in zip(text(english), text(vietnamese)) { #expect(one != other) }
        }
        let blocked: [StatementCost.Blocked?] = StatementCost.Blocked.allCases + [nil]
        let work: [StatementCost.Work?] = StatementCost.Work.allCases + [nil]
        for level in blocked {
            for amount in work {
                let cost = StatementCost(blocked: level, work: amount)
                let other = WaitingTable(table: TableRef(name: "p"), blocked: level ?? .writes)
                expectTranslated { [SchemaReviewText.note(of: cost, on: "t", and: [other], bundle: $0).text] }
            }
        }
        let results: [RowCheckResult] = [
            .found, .noneFound, .notChecked(.openTransaction), .notChecked(.noReadOnlyConnection), .notChecked(.tooManyRows),
            .notChecked(.tookTooLong), .notChecked(.notYetThere), .notChecked(.failed("x")),
        ]
        let rules: [RowRequirement.Rule] = [
            .noRows(newColumn: "c"), .noNull(column: "c"), .unique(columns: ["c"]), .reference(columns: ["c"], table: "p"), .check(condition: "c > 0"),
            .sameKey(column: "c", isRowNumber: true), .sameKey(column: "c", isRowNumber: false),
        ]
        for rule in rules {
            let requirement = RowRequirement(table: Self.orders, tableNow: Self.orders, rule: rule, queries: nil)
            for result in results { expectTranslated { [SchemaReviewText.note(of: requirement, result: result, bundle: $0).text] } }
        }
        let column = ColumnSpec(name: "a", type: "int")
        let named = PlannedStatement(sql: "x", changes: [
            .renameTable(Self.orders, to: "sales"), .renameColumn(Self.orders, from: "a", to: "b"), .dropColumn(Self.orders, column),
        ])
        #expect(SchemaReviewText.oldNames(in: named).count == 3)
        expectTranslated { bundle in SchemaReviewText.oldNames(in: named, bundle: bundle).map(\.text) }
        expectTranslated { bundle in SchemaReviewText.losses(in: Self.dropped, bundle: bundle).map(\.text) }
        let removed = PlannedStatement(sql: "x", changes: [.dropTable(Self.orders, TableSpec(columns: []))])
        expectTranslated { bundle in SchemaReviewText.losses(in: removed, bundle: bundle).map(\.text) }

        var reach = SchemaReach()
        expectTranslated { bundle in SchemaReviewText.notes(of: reach, bundle: bundle).map(\.text) }
        reach.isSchemaRead = true
        expectTranslated { bundle in SchemaReviewText.notes(of: reach, bundle: bundle).map(\.text) }
        for queries in [nil, [], ["SELECT 1"]] as [[String]?] {
            reach.queries = queries
            expectTranslated { [SchemaReviewText.queries(in: reach, bundle: $0).text] }
        }
        (reach.views, reach.tables, reach.queries, reach.unreadViews) = ([Self.orders], [Self.orders], ["SELECT 1"], 2)
        expectTranslated { bundle in SchemaReviewText.notes(of: reach, bundle: bundle).map(\.text) }
        for routines in [nil, RoutineReach()] { expectTranslated { [SchemaReviewText.others(besides: routines, bundle: $0).text] } }
        for driver in [DriverID.postgres, .sqlite] {
            expectTranslated { bundle in SchemaReviewText.notes(of: RoutineReach(), on: driver, bundle: bundle).map(\.text) }
        }
        var known = Self.routines()
        known.removed = known.matches
        known.matches.append(.init(id: known.namedAbove[0], basis: .view, isReadInFull: true, isDisabled: true))
        (known.readAt, known.uncheckedTables) = (ListedRoutines.readAt, [Self.orders])
        expectTranslated { bundle in SchemaReviewText.notes(of: known, on: .postgres, bundle: bundle).map(\.text) }
        reach.routines = known
        expectTranslated { [SchemaReviewText.summary(of: reach, bundle: $0), SchemaReviewText.more(3, $0)] }

        let server = SchemaServer(driver: .postgres, version: "23")
        let used = SchemaFacts.Table(rows: 3, bytes: 4_096, use: .init(sessions: 2, oldest: .seconds(90)))
        for facts in [SchemaFacts(), SchemaFacts(tables: [Self.orders: used], replicas: 2)] {
            for ddl in [TransactionDialect.DDLBehavior.transactional, .implicitCommit] {
                expectTranslated { bundle in
                    SchemaReviewText.facts(facts, of: [Self.orders], on: server, ddl: ddl, bundle: bundle).map(\.text)
                }
            }
        }
    }

    // MARK: Functions, procedures and triggers

    /// One that the server names, one that was found in its text and not read
    /// in full, and some of which less is known.
    private static func routines() -> RoutineReach {
        var routines = RoutineReach()
        routines.matches = [
            .init(id: RoutineID(kind: .trigger, name: "log_order", database: "shop", table: orders), basis: .server, isReadInFull: true),
            .init(id: RoutineID(kind: .procedure, name: "close_month", database: "shop"), basis: .text, isReadInFull: false),
        ]
        routines.namedAbove = [RoutineID(kind: .function, name: "labels()", database: "shop")]
        routines.notReadInFull = ["export", "run_any", "sealed"].map { RoutineID(kind: .procedure, name: $0, database: "shop") }
        (routines.withoutColumn, routines.searched) = (2, 40)
        return routines
    }

    @Test func eachRoutineIsNamedWithItsMark() throws {
        let english = try bundle("en"), notes = SchemaReviewText.notes(of: Self.routines(), on: .postgres, bundle: english)
        #expect(notes.map(\.mark) == [.measured, .estimated, .measured, .notChecked, .notChecked])
        #expect(notes[0].text.hasSuffix(": shop.log_order on shop.orders"))
        #expect(notes[1].text.hasSuffix(": shop.close_month (not read in full)"))
        #expect(notes[3].text.hasSuffix(": 2") && notes[4].text.hasSuffix(": 3"))
        var uncertain = Self.routines()
        uncertain.isNamedAboveCertain = false
        #expect(SchemaReviewText.notes(of: uncertain, on: .postgres, bundle: english)[2].mark == .estimated)
        var reach = SchemaReach()
        reach.routines = Self.routines()
        #expect(SchemaReviewText.summary(of: reach, bundle: english)
            == "What this touches: Functions, procedures and triggers: 3, not known: 5")
        #expect(SchemaReviewText.summary(of: reach, bundle: try bundle("vi")).hasSuffix("Hàm, thủ tục và trigger: 3, chưa rõ: 5"))
        #expect(SchemaReviewText.others(besides: reach.routines, bundle: english).text
            == "Other applications were not checked and may use it too.")
    }

    /// A zero alone would read as if nothing used it.
    @Test func theHeadCountsWhatIsNotKnown() throws {
        var reach = SchemaReach(), routines = RoutineReach()
        routines.searched = 50
        routines.notReadInFull = (0..<43).map { RoutineID(kind: .procedure, name: "p\($0)", database: "shop") }
        reach.routines = routines
        let english = try bundle("en")
        #expect(SchemaReviewText.summary(of: reach, bundle: english)
            == "What this touches: Functions, procedures and triggers: 0, not known: 43")
        reach.routines = RoutineReach()
        #expect(SchemaReviewText.summary(of: reach, bundle: english) == "What this touches: Functions, procedures and triggers: 0")
    }

    @Test func howARoutineUsesItIsSaidOfEachKind() throws {
        let english = try bundle("en"), trigger = RoutineID(kind: .trigger, name: "log", database: "shop", table: Self.orders)
        var routines = RoutineReach()
        routines.removed = [.init(id: trigger, basis: .server, isReadInFull: true, isDisabled: true)]
        routines.matches = [.init(id: RoutineID(kind: .procedure, name: "mail", database: "shop"), basis: .view, isReadInFull: true)]
        let notes = SchemaReviewText.notes(of: routines, on: .postgres, bundle: english)
        #expect(notes.map(\.mark) == [.measured, .estimated])
        #expect(notes.map(\.text) == [
            "Triggers that are removed with the table: shop.log on shop.orders (off)",
            "Functions, procedures and triggers that use a view of it: shop.mail",
        ])
    }

    /// They were made or changed since, for all that is known.
    @Test func theLinesSayWhenTheyWereRead() throws {
        let english = try bundle("en"), read = "Last read on \(RoutinesText.date(ListedRoutines.readAt))."
        var routines = Self.routines()
        routines.readAt = ListedRoutines.readAt
        let notes = SchemaReviewText.notes(of: routines, on: .postgres, bundle: english)
        #expect(notes[0].text.hasSuffix(": shop.log_order on shop.orders · " + read))
        #expect(notes.filter { $0.text.contains(read) }.count == 1)
        var none = RoutineReach()
        (none.searched, none.readAt) = (12, ListedRoutines.readAt)
        #expect(SchemaReviewText.notes(of: none, on: .postgres, bundle: english).first?.text.hasSuffix("that were read. " + read) == true)
    }

    /// What is known of the other tables stays.
    @Test func aTableThatWasNotCheckedIsNamed() throws {
        var routines = Self.routines(), reach = SchemaReach()
        routines.uncheckedTables = [TableRef(database: "shop", name: "bills")]
        let english = try bundle("en"), last = SchemaReviewText.notes(of: routines, on: .postgres, bundle: english).last
        #expect(last == SchemaNote(
            mark: .notChecked, text: "Tables whose functions, procedures and triggers were not checked: shop.bills"
        ))
        var none = RoutineReach()
        none.uncheckedTables = routines.uncheckedTables
        reach.routines = none
        #expect(!SchemaReviewText.summary(of: reach, bundle: english).contains("procedures"))
    }

    /// The list can be empty because the account may not see them.
    @Test func theHeadCountsNothingInAListWithAGap() throws {
        var reach = SchemaReach(), routines = RoutineReach()
        routines.listGaps = [.missingRight("TRIGGER")]
        reach.routines = routines
        let english = try bundle("en")
        #expect(!SchemaReviewText.summary(of: reach, bundle: english).contains("triggers"))
        // What was found is counted all the same.
        reach.routines?.removed = [.init(id: RoutineID(kind: .trigger, name: "log", database: "shop"), basis: .server, isReadInFull: true)]
        #expect(SchemaReviewText.summary(of: reach, bundle: english) == "What this touches: Functions, procedures and triggers: 1")
    }

    @Test func unreadRoutinesKeepTheOldSentence() throws {
        let english = try bundle("en")
        #expect(SchemaReviewText.others(besides: nil, bundle: english)
            == SchemaNote(mark: .notChecked, text: "Functions, procedures, triggers and other applications were not checked. They may use it too."))
        #expect(!SchemaReviewText.summary(of: SchemaReach(), bundle: english).contains("procedures"))
    }

    /// What was found stands with the number of those that were read.
    @Test func anEmptyResultMakesNoClaim() throws {
        var routines = RoutineReach()
        routines.searched = 12
        let notes = SchemaReviewText.notes(of: routines, on: .postgres, bundle: try bundle("en"))
        #expect(notes.map(\.mark) == [.estimated])
        #expect(notes[0].text.contains("among the 12 that were read"))
        // Of an empty list nothing was read.
        let empty = SchemaReviewText.notes(of: RoutineReach(), on: .postgres, bundle: try bundle("en"))
        #expect(empty == [SchemaNote(mark: .measured, text: "No functions, procedures or triggers in the list of the server.")])
        #expect(SchemaReviewText.notes(of: RoutineReach(), on: .sqlite, bundle: try bundle("en")).map(\.text) == ["No triggers."])
    }

    @Test func theReviewNamesWhatTheAccountMayNotSee() {
        var routines = RoutineReach()
        routines.listGaps = [.missingRight("SHOW_ROUTINE")]
        let gaps = SchemaReviewText.notes(of: routines, on: .mysql).filter { $0.mark == .notChecked }
        #expect(gaps.count == 1 && gaps.first?.text == RoutineWords.listReason(.missingRight("SHOW_ROUTINE")))
        // SQL Server says of no single one that it is hidden.
        #expect(SchemaReviewText.notes(of: RoutineReach(), on: .sqlserver).map(\.text).dropFirst()
            == [L("SQL Server lists only what the account may see.")])
    }

    /// The warnings have the word of the server, and the lines below leave it
    /// to them.
    @Test func aRoutineIsNamedOnceInTheReview() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE orders (a INT)"]) { fixture in
            let ids = ["told()", "read()"].map { RoutineID(kind: .function, name: $0, database: "shop") }
            var dependent = ColumnDependent(column: "a", kind: .other, name: "function shop.told()", outcome: .refused)
            dependent.routine = ids[0]
            let statement = PlannedStatement(
                sql: "x", risks: [.columnUsed(RemovedColumnUses(table: Self.orders, column: "a", dependents: [dependent]))],
                changes: [.dropColumn(Self.orders, ColumnSpec(name: "a", type: "int"))]
            )
            let users = ids.map { id in
                let use = RoutineUse(target: .object(Self.orders), action: .reads, basis: .text)
                return RoutineReach.User(id: id, uses: RoutineUses(uses: [use], gaps: []), texts: ["SELECT a FROM orders"])
            }
            let routines = RoutineReach(
                of: [statement], users: users, canBeMissing: [], searched: 2, listGaps: [], views: [], driver: .postgres
            )
            let details = SchemaReviewDetails(statements: [statement], driver: .postgres, dialect: SQLiteDialect(), sources: .init(
                version: { nil }, facts: { _, _ in SchemaFacts() }, reach: { _ in SchemaReach() }, check: { _, _ in .noneFound }, open: { _ in },
                routines: { _, _ in routines }
            ))
            let model = ReviewChangesSheetModel(statements: [statement], changesSchema: true, details: details, session: fixture.session) { _ in nil }
            await details.load()
            let found = try #require(details.reach?.routines)
            let said = model.warnings + SchemaReviewText.notes(of: found, on: details.driver).map(\.text)
            #expect(said.filter { $0.contains("told()") }.count == 1)
            #expect(said.filter { $0.contains("read()") }.count == 1)
        }
    }

    /// Neither the other notes nor Commit wait for the store.
    @Test func theRoutinesHoldNothingUp() async throws {
        let gate = HeldStatement()
        defer { gate.release() }
        let details = SchemaReviewDetails(statements: [Self.dropped], driver: .postgres, dialect: SQLiteDialect(), sources: .init(
            version: { "16.4" }, facts: { _, _ in SchemaFacts() }, reach: { _ in SchemaReach() }, check: { _, _ in .noneFound }, open: { _ in },
            routines: { _, _ in
                await gate.hold("")
                return RoutineReach()
            }
        ))
        let loading = Task { await details.load() }
        try await until { await details.facts != nil }
        try await until { await !details.isLoading }
        #expect(details.isReadingRoutines && details.reach != nil && details.reach?.routines == nil)
        #expect(await details.endReading() == false)
        gate.release()
        await loading.value
        #expect(details.reach?.routines != nil && !details.isReadingRoutines)
    }

    /// The option for tables in use shows other statements, and then these
    /// again, before the store has answered for them.
    @Test func whatWasCutShortIsReadAgain() async throws {
        let gate = HeldStatement()
        defer { gate.release() }
        let details = SchemaReviewDetails(statements: [Self.dropped], driver: .postgres, dialect: SQLiteDialect(), sources: .init(
            version: { "16.4" }, facts: { _, _ in SchemaFacts() }, reach: { _ in SchemaReach() }, check: { _, _ in .noneFound }, open: { _ in },
            routines: { _, _ in
                await gate.hold("")
                return RoutineReach()
            }
        ))
        let first = Task { await details.load() }
        try await until { await details.facts != nil }
        try await until { await !details.isLoading }
        first.cancel()
        let second = Task { await details.load() }
        await first.value
        #expect(details.reach?.routines == nil)
        try await until { await details.isReadingRoutines }
        gate.release()
        await second.value
        #expect(details.reach?.routines != nil && !details.isReadingRoutines)
    }

    /// The parts put together: the version, the counted rows, the stored
    /// schema and a check of a real file.
    @Test func theWorkspaceLooksThemUp() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("data.sqlite").path
        FileManager.default.createFile(atPath: database, contents: nil)
        let setup = try await SQLiteDriver().connect(.sqlite(path: database))
        for sql in ["CREATE TABLE t (id INTEGER PRIMARY KEY, code TEXT)", "INSERT INTO t (code) VALUES ('a'), ('a')"] {
            for try await _ in setup.execute(sql) {}
        }
        await setup.close()
        let workspace = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path)
        await workspace.openSQLiteFile(at: URL(fileURLWithPath: database))
        let table = try #require(workspace.objects.first { $0.name == "t" })
        let original = try #require(await workspace.tableDesign(of: table))
        var edited = original
        edited.indexes.append(IndexDesign(name: "u", columns: ["code"], isUnique: true))
        let review = try #require(workspace.reviewAlteration(original: original, edited: edited) {})
        let details = try #require(review.details)

        await details.load()
        #expect(details.facts?.tables.values.first?.rows == 2)
        #expect(details.costs.count == 1 && details.costs[0]?.work == .readsRows)
        #expect(details.canCheck)
        await details.check()?.value
        #expect(Array(details.results.values) == [.found])

        let query = try #require(details.notes(at: 0).last?.query)
        details.open(query)
        guard case .editor(let document)? = workspace.activeTab else { Issue.record("no editor tab"); return }
        #expect(document.text == query + ";")
        workspace.disconnect()
    }

    // MARK: The gentler form

    private func choice(isOn: Bool, ran: @escaping @MainActor (Bool) -> Void = { _ in }) -> ReviewChangesSheetModel.OnlineChoice {
        let build = SchemaChange.createIndex(Self.orders, IndexSpec(name: "u", columns: ["code"], isUnique: true))
        let step = PlannedStatement(
            sql: "CREATE UNIQUE INDEX CONCURRENTLY u ON orders (code)", changes: [build], online: .concurrentIndex(Self.orders)
        )
        return .init(change: .postgres, isOn: isOn) { isOnline in
            .init(statements: isOnline ? [step] : [Self.unique]) { _ in
                ran(isOnline)
                return "refused"
            }
        }
    }

    /// What is shown, what is confirmed and what runs change together.
    @Test func theOptionChangesTheListAndWhatRuns() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            var ran: [Bool] = []
            let model = ReviewChangesSheetModel(choice: choice(isOn: true) { ran.append($0) }, session: fixture.session)
            #expect(model.isOnline && model.script.contains("CONCURRENTLY"))
            #expect(model.warnings.contains(SchemaReviewText.severalSteps()))
            await model.commit()?.value

            model.setOnline(false)
            #expect(!model.isOnline && !model.script.contains("CONCURRENTLY") && model.error == nil)
            #expect(!model.warnings.contains(SchemaReviewText.severalSteps()))
            await model.commit()?.value
            #expect(ran == [true, false])
        }
    }

    /// The review of a plan has a file and a note of its own, also with the
    /// option.
    @Test func aPlanKeepsItsFileAndItsNoteWithTheOption() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let model = ReviewChangesSheetModel(
                choice: choice(isOn: true), session: fixture.session, fileName: "plan", partialNote: { "left" }, keepsPart: { true }
            )
            #expect(model.fileName == "plan" && model.partialNote == nil)
            await model.commit()?.value
            #expect(model.partialNote == "left" && model.isPartlyApplied && model.error == "refused")
        }
    }

    @Test func theOptionIsWordedForTheEngine() throws {
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        for change in [OnlineSchemaChange.postgres, .mysql, .sqlServer] {
            #expect(SchemaReviewText.label(of: change, bundle: english) != SchemaReviewText.label(of: change, bundle: vietnamese))
            let text = SchemaReviewText.explanation(of: change, bundle: english)
            #expect(text.contains("5 seconds") && text != SchemaReviewText.explanation(of: change, bundle: vietnamese))
        }
        let steps: [OnlineStep] = [.lockLimit, .noLockLimit, .concurrentIndex(Self.orders), .unvalidated, .validation(name: "c"), .onlineOrRefused]
        for step in steps {
            let statement = PlannedStatement(sql: "x", online: step)
            let texts = SchemaReviewText.online(statement, cost: nil, engine: .postgres, bundle: english)
            #expect(texts.count == 1 && texts != SchemaReviewText.online(statement, cost: nil, engine: .postgres, bundle: vietnamese))
        }
        let refused = PlannedStatement(sql: "x", online: .onlineOrRefused)
        func text(_ engine: KeptPlan.Engine, _ blocked: StatementCost.Blocked?, _ bundle: Bundle) -> String {
            let cost = StatementCost(blocked: blocked, work: nil)
            return SchemaReviewText.online(refused, cost: cost, engine: engine, bundle: bundle).first?.text ?? ""
        }
        #expect(text(.mysql, .writes, english).contains("Switch the option off"))
        #expect(text(.mariadb, .writes, english) == text(.mysql, .writes, english))
        // Nothing is refused there because of a lock that is already held.
        let held = text(.sqlserver, .writes, english)
        #expect(held.contains("Others wait until the end") && held != text(.sqlserver, .writes, vietnamese))
        #expect(text(.sqlserver, .nothing, english) == text(.mysql, .nothing, english))
        // What an earlier statement keeps is not known for every key.
        let unknown = text(.sqlserver, nil, english)
        #expect(unknown.contains("If an earlier statement keeps its lock") && unknown != text(.sqlserver, nil, vietnamese))
    }

    /// Not every statement is refused there: some have no online form, and
    /// the server ignores the wish for a column of a system-versioned table.
    @Test func theOptionPromisesNoMoreThanSQLServerDoes() throws {
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        #expect(SchemaReviewText.label(of: .sqlServer, bundle: english) != SchemaReviewText.label(of: .mysql, bundle: english))
        #expect(SchemaReviewText.explanation(of: .sqlServer, bundle: english).contains("until the last statement has run"))
        let retyped = SchemaChange.alterColumn(
            Self.orders, from: ColumnSpec(name: "code", type: "int"), to: ColumnSpec(name: "code", type: "bigint")
        )
        let statement = PlannedStatement(sql: "x", changes: [retyped], online: .onlineOrRefused)
        func text(_ engine: KeptPlan.Engine, _ bundle: Bundle) -> String? {
            SchemaReviewText.online(statement, cost: nil, engine: engine, bundle: bundle).first?.text
        }
        #expect(text(.sqlserver, english)?.contains("system-versioned") == true)
        #expect(text(.sqlserver, english) != text(.sqlserver, vietnamese))
        #expect(text(.mysql, english)?.contains("system-versioned") == false)
    }

    @Test func aRefusalPointsAtTheOption() throws {
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        let planned = [
            PlannedStatement(sql: "SET LOCK_TIMEOUT 5000", online: .lockLimit), PlannedStatement(sql: "x", online: .onlineOrRefused),
        ]
        let refused = DriverError.queryFailed(message: "x", code: 1712)
        func hint(at position: Int?, _ bundle: Bundle) -> String? {
            SchemaReviewText.hint(after: refused, at: position, of: planned, driver: .sqlserver, bundle: bundle)
        }
        #expect(hint(at: 1, english)?.contains("\"Use online operations\"") == true)
        #expect(hint(at: 1, vietnamese) != hint(at: 1, english))
        #expect(hint(at: 0, english) == nil && hint(at: nil, english) == nil)
        let usual = SchemaReviewText.hint(after: refused, at: 0, of: [PlannedStatement(sql: "x")], driver: .sqlserver, bundle: english)
        #expect(usual == nil)
    }

    @Test func theLockOfAnEarlierStatementIsNotCalledARefusal() async {
        let added = PlannedStatement(sql: "x", changes: [.addColumn(Self.orders, ColumnSpec(name: "note", type: "int"))])
        let build = PlannedStatement(sql: "x", changes: Self.unique.changes, online: .onlineOrRefused)
        let details = made([added, build], on: .sqlserver, version: "16.0.4135.4")
        await details.load()
        let texts = details.notes(at: 1).map(\.text)
        #expect(texts.contains { $0.contains("Blocks reads and writes") })
        #expect(texts.contains { $0.contains("keeps its lock") } && !texts.contains { $0.contains("refuses") })
    }

    /// The table that a key refers to is named, with a lock of its own where
    /// an earlier statement holds the changed table with a stricter one.
    @Test func theOtherTableOfAKeyIsNamed() async {
        let key = ForeignKeySpec(constraintName: "k", column: "user_id", referencedTable: "users", referencedColumn: "id")
        let dropped = PlannedStatement(sql: "x", changes: [.dropForeignKey(Self.orders, key)])
        let column = PlannedStatement(sql: "x", changes: [.addColumn(Self.orders, ColumnSpec(name: "note", type: "int"))])
        let added = PlannedStatement(sql: "x", changes: [.addForeignKey(Self.orders, key)])
        func note(_ statements: [PlannedStatement]) async -> String {
            let details = made(statements)
            await details.load()
            return details.notes(at: statements.count - 1).first?.text ?? ""
        }
        #expect(await note([dropped]).contains("The same goes for \"users\""))
        #expect(await note([dropped, added]).contains("The same goes for \"users\""))
        let behind = await note([column, added])
        #expect(behind.contains("nobody else can use \"orders\"") && behind.contains("others can read \"users\""))
    }

    /// The build waits for older transactions without a limit, so it can be
    /// stopped, and what Stop leaves is said. The limit before it has no
    /// number, since a failure does not count it.
    @Test func aBuildThatWaitsCanBeStopped() async throws {
        let build = PlannedStatement(sql: "x", changes: Self.unique.changes, online: .concurrentIndex(Self.orders))
        let planned = [PlannedStatement(sql: "SET lock_timeout = '0s'", online: .noLockLimit), build]
        #expect(SchemaReviewText.number(of: 0, in: planned) == nil && SchemaReviewText.number(of: 1, in: planned) == 1)
        let (english, vietnamese) = (try bundle("en"), try bundle("vi"))
        let step = SchemaReviewText.step(1, of: planned, bundle: english)
        #expect(step.hasPrefix("Step 1 of 1") && step.contains("older transactions"))
        #expect(step != SchemaReviewText.step(1, of: planned, bundle: vietnamese))
        let stopping = SchemaReviewText.stopping(planned, bundle: english)
        #expect(stopping.contains("incomplete index") && stopping.contains("not checked against all rows"))
        #expect(stopping != SchemaReviewText.stopping(planned, bundle: vietnamese))
        let note = SchemaReviewText.online(build, cost: nil, engine: .postgres, bundle: english).first?.text
        #expect(note?.contains("\"Processes\" shows them") == true)

        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let gate = HeldStatement()
            let choice = ReviewChangesSheetModel.OnlineChoice(change: .postgres, isOn: true) { isOnline in
                .init(statements: isOnline ? planned : [Self.unique]) { _ in
                    await gate.hold("")
                    return Task.isCancelled ? "stopped" : nil
                }
            }
            let model = ReviewChangesSheetModel(choice: choice, session: fixture.session)
            model.typedName = model.expectedName ?? ""
            let work = try #require(model.commit())
            #expect(model.canStop)
            model.stop()
            await work.value
            #expect(model.error == "stopped" && !model.canStop)
            model.setOnline(false)
            model.typedName = model.expectedName ?? ""
            let usual = try #require(model.commit())
            #expect(!model.canStop)
            gate.release()
            await usual.value
        }
    }

    /// It stands below "is not known" too, after the connection was lost.
    @Test func whatMayBeAppliedIsNotSaidToBe() throws {
        let text = SchemaReviewText.cannotRunAgain(bundle: try bundle("en"))
        #expect(text.contains("or may be"))
        #expect(text != SchemaReviewText.cannotRunAgain(bundle: try bundle("vi")))
    }

    /// The server reads every row to check a constraint, which takes long on
    /// a large table.
    @Test func theCheckOfAConstraintCanBeStopped() async throws {
        let change = SchemaChange.addCheck(Self.orders, CheckSpec(name: "c", condition: "id > 0"))
        let planned = [
            PlannedStatement(sql: "SET lock_timeout = '5s'", online: .lockLimit),
            PlannedStatement(sql: "x", changes: [change], online: .unvalidated),
            PlannedStatement(sql: "y", changes: [change], online: .validation(name: "c")),
        ]
        // It waits for nobody.
        let step = SchemaReviewText.step(2, of: planned, bundle: try bundle("en"))
        #expect(step.hasPrefix("Step 2 of 2") && !step.contains("older transactions"))

        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let gate = HeldStatement()
            let choice = ReviewChangesSheetModel.OnlineChoice(change: .postgres, isOn: true) { _ in
                .init(statements: planned) { _ in
                    await gate.hold("")
                    return Task.isCancelled ? "stopped" : nil
                }
            }
            let model = ReviewChangesSheetModel(choice: choice, session: fixture.session)
            model.typedName = model.expectedName ?? ""
            let work = try #require(model.commit())
            #expect(model.canStop)
            model.stop()
            await work.value
            #expect(model.error == "stopped" && !model.canStop)
        }
    }

    @Test func stepsOnTheirOwnAreNotSaidToBeUndoneTogether() {
        let build = PlannedStatement(sql: "x", changes: Self.unique.changes, online: .concurrentIndex(Self.orders))
        #expect(made([build]).ddl == .notApplicable && made([Self.unique]).ddl == .transactional)
    }

    /// One writer has the whole file, so there is nothing to choose.
    @Test func aFileHasNoOption() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let model = ReviewChangesSheetModel(statements: [Self.unique], changesSchema: true, session: fixture.session) { _ in nil }
            #expect(model.onlineChoice == nil)
            model.setOnline(true)
            #expect(!model.isOnline)
        }
    }
}
