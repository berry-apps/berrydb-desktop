import BerryAI
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// What the tabs of objects, charts, users and costly statements say, and
/// what they leave out.
@MainActor
@Suite("What the tab of an object says")
struct ObjectFactsTests {
    private let masked = TabReader(names: ["orders"], language: .sql(.postgres))
    private let everything = TabReader(
        names: ["orders"], language: .sql(.postgres), access: TabAccess(givesRows: true, keepsOwnText: true)
    )

    private func text(_ facts: TabFacts) -> String { facts.part(limit: 200_000).text }

    private func state(
        of object: SchemaObject, at section: ObjectTabState.Section = .definition, driver: DriverID = .postgres, definition: String,
        stats: TableStats? = nil
    ) async -> ObjectTabState {
        let server = ObjectServer()
        server.change { answers in
            answers.definition = definition
            if let stats { answers.stats = stats }
            answers.rules?.comment = answers.stats.comment ?? ""
        }
        let state = ObjectTabState(object, at: section, driver: driver, database: "shop", reader: server.reader, now: { ObjectSamples.day })
        state.show(section)
        await state.waitUntilRead()
        return state
    }

    // MARK: Objects

    @Test func aTable() async {
        let tab = await state(of: ObjectSamples.object(), at: .overview, definition: "")
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("The details of the table public.orders. The overview is on the screen."), "\(said)")
        #expect(said.contains("Rows: 1284000, an estimate of the database."))
        #expect(said.contains("default 'open'::character varying"))
        #expect(said.contains("Foreign key of public.orders (customer_id) to public.customers"))
        #expect(said.contains("Comment: One row for each order of the shop."))
        // A default and a comment can hold a value.
        let kept = text(TabFacts(tab, masked))
        #expect(kept.contains("Column status"))
        #expect(!kept.contains("'open'") && !kept.contains("One row for each"), "\(kept)")
    }

    @Test(arguments: [
        (SchemaObjectKind.table, DriverID.postgres, "Statistics are missing. ANALYZE collects them."),
        (.view, .postgres, "A view holds no rows of its own."), (.table, .mysql, "The database gives no number."),
    ])
    func whyThereIsNoNumberIsGiven(kind: SchemaObjectKind, driver: DriverID, reason: String) async {
        let stats = TableStats(estimatedRowCount: nil, sizeBytes: kind == .view ? 0 : 8_192, engine: nil, comment: nil)
        let tab = await state(of: ObjectSamples.object("orders", kind), at: .overview, driver: driver, definition: "", stats: stats)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("The number of rows is not known. \(reason)"), "\(said)")
    }

    @Test(arguments: [
        (Evidence.Source.catalog, "read from the catalog of the server."), (.counters(since: nil), "from the counters of the server."),
        (.names, "concluded from names and types."), (.definitionText, "found by the app in the text of a definition."),
        (.unknown, "from a source that this version of the app does not know."),
    ])
    func aNumberSaysWhereItComesFrom(source: Evidence.Source, basis: String) async {
        let stats = TableStats(
            estimatedRowCount: 12, sizeBytes: nil, engine: nil, comment: nil, rowEvidence: Evidence(count: .estimate, source: source)
        )
        let tab = await state(of: ObjectSamples.object(), at: .overview, definition: "", stats: stats)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("Rows: 12, \(basis)"), "\(said)")
    }

    @Test(arguments: [
        (Evidence.Count.exact, Evidence.Source.query, "counted."), (.estimate, .query, "an estimate of the database."),
        (.sample, .query, "worked out from a sample of the rows."), (.sample, .unknown, "worked out from a sample of the rows."),
        (.atLeast, .query, "from a count that ended early, so there can be more."),
        (.atLeast, .unknown, "from a count that ended early, so there can be more."),
    ])
    func aNumberSaysWhatItIsWorth(count: Evidence.Count, source: Evidence.Source, basis: String) async {
        let stats = TableStats(
            estimatedRowCount: 12, sizeBytes: nil, engine: nil, comment: nil, rowEvidence: Evidence(count: count, source: source)
        )
        let tab = await state(of: ObjectSamples.object(), at: .overview, definition: "", stats: stats)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("Rows: 12, \(basis)"), "\(said)")
    }

    /// The words of the server can hold the path of a file.
    @Test func whatTheServerSaysOfATableItCannotOpenIsLeftOut() async {
        let stats = TableStats(
            estimatedRowCount: nil, sizeBytes: nil, engine: "MyISAM", comment: nil,
            rowEvidence: Evidence(count: .notCounted, reason: .failed("Can't find file: './d/gone.MYI'"))
        )
        let tab = await state(of: ObjectSamples.object(), at: .overview, driver: .mysql, definition: "", stats: stats)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("The number of rows is not known. It could not be read.") && !said.contains("gone.MYI"), "\(said)")
    }

    /// The page shows the same.
    @Test(arguments: [
        (false, "Rows: at least 41000. The count ended early, so there can be more."), (true, "Rows: 41000, counted. The size was not read."),
    ])
    func aCountThatWasNotWaitedForIsGiven(isComplete: Bool, words: String) async throws {
        let server = ObjectServer()
        server.change {
            $0.countRefusal = .countTookTooLong
            $0.passedRows = 41_000
            $0.isCountComplete = isComplete
        }
        let tab = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: .sqlite, database: "shop", reader: server.reader, now: { ObjectSamples.day }
        )
        tab.show(.overview)
        await tab.waitUntilRead()
        try await until { await tab.passedRows != nil }
        let said = text(TabFacts(tab, everything))
        #expect(said.contains(words), "\(said)")
    }

    /// The page names the account that a routine runs as, for the person alone.
    @Test func accountsAreNotInFacts() async {
        let server = ObjectServer()
        server.change { $0.routines = [ListedRoutines.closeMonth] }
        let tab = ObjectTabState(
            ObjectSamples.object("close_month", .procedure), at: .overview, driver: .postgres, database: "shop", reader: server.reader
        )
        tab.show(.overview)
        await tab.waitUntilRead()
        #expect(tab.routines.value?.first?.entry.facts.runsAs == .owner(ListedRoutines.owner))
        let said = text(TabFacts(tab, everything))
        #expect(!said.contains(ListedRoutines.owner) && !said.contains("audit_log"), "\(said)")
        #expect(!said.contains("Rows:"), "\(said)")
        #expect(said.contains("What it uses and its properties are on the screen and are not given."))
    }

    @Test(arguments: [SchemaObjectKind.function, .procedure])
    func theSourceOfARoutineIsNotGiven(kind: SchemaObjectKind) async {
        let tab = await state(of: ObjectSamples.object("ship", kind), definition: "CREATE \(kind.rawValue) ship() AS 'zq918273'")
        #expect(tab.definition.value?.contains("zq918273") == true)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("The source of a function or procedure is not given."))
        #expect(!said.contains("zq918273"), "\(said)")
    }

    @Test func theAccountThatMadeATriggerIsNotGiven() async {
        let source = "CREATE DEFINER=`ann`@`10.0.0.5` TRIGGER stamp BEFORE INSERT ON orders FOR EACH ROW SET NEW.note = 'zq918273'"
        let tab = await state(of: ObjectSamples.object("stamp", .trigger), driver: .mysql, definition: source)
        let said = text(TabFacts(tab, everything)), kept = text(TabFacts(tab, masked))
        #expect(said.contains("CREATE TRIGGER stamp") && said.contains("zq918273"), "\(said)")
        #expect(!said.contains("ann") && !said.contains("10.0.0.5"), "\(said)")
        #expect(!kept.contains("zq918273"), "\(kept)")
    }

    /// MySQL gives the body of a trigger without the words that create it.
    @Test(arguments: [
        "BEGIN SET @api_key = 'zq918273'; SET NEW.note = 'as before'; END",
        "CREATE TRIGGER stamp BEFORE INSERT ON orders FOR EACH ROW BEGIN SET @api_key = 'zq918273'; SET NEW.note = 'as before'; END",
    ])
    func theDefinitionOfATriggerIsMaskedAsARoutine(source: String) async {
        let tab = await state(of: ObjectSamples.object("stamp", .trigger), driver: .mysql, definition: source)
        let said = text(TabFacts(tab, everything)), kept = text(TabFacts(tab, masked))
        #expect(said.contains("SET @api_key = '\(SQLSecretRedactor.mask)'") && said.contains("as before"), "\(said)")
        #expect(!said.contains("zq918273") && !kept.contains("zq918273"), "\(said)")
    }

    @Test func aTriggerWhoseQuotesDoNotCloseIsNotGiven() async {
        let tab = await state(of: ObjectSamples.object("stamp", .trigger), driver: .mysql, definition: "BEGIN SET @a = 'zq918273; END")
        for reader in [everything, masked] {
            let said = text(TabFacts(tab, reader))
            #expect(said.contains("The definition is not given: where its quotes end is not clear."), "\(said)")
            #expect(!said.contains("zq918273"), "\(said)")
        }
    }

    /// Spider keeps the host and the account in the comment of a table.
    @Test(arguments: [("SPIDER", false), ("InnoDB", true)])
    func theCommentOfATableOnAnotherServer(engine: String, isGiven: Bool) async {
        let stats = TableStats(estimatedRowCount: 5, sizeBytes: nil, engine: engine, comment: "srv zqhost")
        let tab = await state(of: ObjectSamples.object(), at: .overview, driver: .mysql, definition: "", stats: stats)
        let said = text(TabFacts(tab, everything))
        #expect(said.contains("Engine: \(engine)."), "\(said)")
        #expect(said.contains("zqhost") == isGiven, "\(said)")
    }

    // MARK: Charts

    @Test func aChartGivesNoValue() async throws {
        let document = EditorDocument(title: "Sales")
        document.loadSnapshotResults([
            (sql: "SELECT name, total FROM orders WHERE city = 'zq-city'", columns: ["name", "total"], rows: [["zq-ann", "918273"], ["zq-bob", "5"]]),
        ])
        for result in document.results { await result.buffer.waitUntilFinished() }
        let chart = ChartTabState(try #require(document.results.first), in: document, driver: .postgres, pasteboard: .withUniqueName())
        chart.model.start()
        await chart.model.waitUntilLoaded()
        let said = text(TabFacts(chart, everything))
        #expect(said.contains("Points: 2.") && said.contains("What the points show is not given."), "\(said)")
        #expect(said.contains("X: name."))
        #expect(!said.contains("zq-ann") && !said.contains("918273"), "\(said)")
        #expect(!text(TabFacts(chart, masked)).contains("zq-city"))
    }

    // MARK: Users and costly statements

    @Test func theUsersOfAServer() async {
        let scope = AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: false))
        let accounts = [
            AccountInfo(AccountName("ann", host: "build01.corp.example"), isAdministrator: true),
            AccountInfo(AccountName("mysql.sys", host: "localhost"), canSignIn: false, isSystem: true),
            AccountInfo(AccountName("web", database: "shop"), kind: .databaseUser(orphaned: false), hasHiddenLogin: true),
        ]
        let model = DatabaseUsersModel()
        #expect(text(TabFacts(users: model, everything)).contains("Nothing is loaded yet."))
        model.load(from: DatabaseUsersSource(
            place: DatabaseUsersSource.Place(sessionID: UUID(), database: nil),
            accounts: { AccountListing(scope: scope, accounts: accounts) },
            access: { _, _ in throw CancellationError() }, tableAccess: { _, _ in [] }, logins: nil
        ))
        await model.waitForReads()
        let said = text(TabFacts(users: model, everything))
        #expect(said.contains("User ann, superuser: yes, can log in: yes"), "\(said)")
        #expect(said.contains("can log in: not checked"), "\(said)")
        #expect(!said.contains("corp.example") && !said.contains("mysql.sys"), "\(said)")
        #expect(said.contains("1 user the server made for itself"))
        #expect(!text(TabFacts(users: model, masked)).contains("ann"))
    }

    @Test func theCostlyStatementsAreNotGiven() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let facts = vm.facts(of: .tool(.statements), everything)
        #expect(facts.entries.isEmpty && text(facts).contains("They are not given here."))
    }

    /// One of them that was opened as a query is still somebody else's.
    @Test func aStatementOfTheServerIsMaskedUntilItIsChanged() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let access = TabAccess(givesRows: true, keepsOwnText: true)
        vm.openServerStatement("SELECT * FROM orders WHERE name = 'zq918273'")
        guard case .editor(let document)? = vm.activeTab else {
            Issue.record("no editor")
            return
        }
        func texts() -> [String?] {
            [vm.read(TabRequest(), access)?.query?.text, vm.activeTabSnapshot()?.text, vm.openTabsSnapshot()?.panes.first?.sql]
        }
        for given in texts() {
            #expect(given?.contains("SELECT * FROM") == true && given?.contains("zq918273") == false, "\(String(describing: given))")
        }
        #expect(throws: ServerStatementForUser.self) { try vm.activeEditorStatements(for: "all") }
        document.text += " LIMIT 5"
        #expect(try vm.activeEditorStatements(for: "all").count == 1)
        for given in texts() { #expect(given?.contains("zq918273") == true) }
    }

    // MARK: Recorded rules

    private func fact(_ name: String, _ before: String?, _ after: String?, isUnreadable: Bool? = nil) -> TableRuleChange.Fact {
        TableRuleChange.Fact(name: name, before: before, after: after, isUnreadable: isUnreadable)
    }

    /// A check without a name is called by its condition, in which a value
    /// can stand.
    @Test func theRulesOfTheSchemaHistory() {
        let changes = [
            TableRuleChange(part: .check, kind: .added, name: nil, relation: nil, facts: [fact("definition", nil, "city <> 'zq918273'")]),
            TableRuleChange(part: .index, kind: .changed, name: "recent", relation: nil, facts: [
                fact("columns", "city, total", "lower(city || 'zq918273')"), fact("filter", "total > 0", nil, isUnreadable: true),
            ]),
            TableRuleChange(part: .viewQuery, kind: .changed, name: nil, relation: nil, facts: [fact("definition", "SELECT 1", "SELECT 'zq918273'")]),
        ]
        let at = Date(timeIntervalSince1970: 1_766_400_000)
        var detail = SchemaHistoryModel.Detail(markID: 1, object: nil)
        detail.groups.append([GraphReader.ChangeEntry(
            at: at, kind: .rulesChanged, database: "app", name: "orders", objectKind: "table", diff: nil, relation: nil, rules: changes
        )])
        detail.isLoading = false
        let mark = SchemaChangeRecord(
            id: 1, profileID: UUID(), at: at, added: 0, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0, rulesChanged: 1
        )
        let shown = ToolScreens.SchemaHistory(marks: .loaded([mark]), shown: [mark], detail: detail)
        let said = text(TabFacts(shown, masked))
        #expect(said.contains("1 with other constraints or index options"), "\(said)")
        #expect(said.contains("added check constraint ") && said.contains("changed index recent") && said.contains("changed query of the view"))
        #expect(said.contains("to not readable for this account"))
        #expect(!said.contains("zq918273"), "\(said)")
        #expect(text(TabFacts(shown, everything)).contains("zq918273"))
    }
}
