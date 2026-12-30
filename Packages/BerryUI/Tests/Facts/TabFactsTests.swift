import BerryAI
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryLicense
import CoreGraphics
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryGraph
@testable import BerryStore
@testable import BerryUI

/// What each kind of tab says to a reader that cannot see it, and what it
/// keeps back.
@MainActor
@Suite("What a tab says")
struct TabFactsTests {
    /// As far as nobody allowed more.
    private let masked = TabReader(names: ["users", "orders"], language: .sql(.postgres))
    private let everything = TabReader(
        names: ["users", "orders"], language: .sql(.postgres), access: TabAccess(givesRows: true, keepsOwnText: true)
    )

    private func text(_ facts: TabFacts, _ reader: TabReader? = nil) -> String {
        let part = facts.part(limit: 200_000)
        return reader?.finished(part) ?? part.text
    }

    private func session(on connection: any DriverConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
    }

    private func buffer(_ columns: [String], _ rows: [[BerryValue]]) async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns.map { ColumnMeta(name: $0, declaredType: "TEXT") }))
            continuation.yield(.rows(rows))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    // MARK: Parts

    private func list(of count: Int) -> TabFacts {
        TabFacts(["A list."], (1...count).map { number in TabFacts.Entry(.table, "t\(number)") { "Table t\(number)" } })
    }

    @Test func aLongListComesInPartsThatSayWhatIsLeftOut() {
        let facts = list(of: 312)
        let first = facts.part(limit: 300)
        #expect(first.listed < 312 && first.total == 312)
        #expect(first.text.contains("Listed here: \(first.listed) of 312 tables."))
        #expect(first.next == first.listed + 1)

        var seen = 0, next: Int? = 1
        for _ in 0..<312 {
            guard let from = next else { break }
            let part = facts.part(from: from, limit: 300)
            #expect(part.text.hasPrefix("A list."))
            #expect(part.text.contains("Table t\(from)"))
            seen += part.listed
            next = part.next
        }
        #expect(seen == 312 && next == nil)
    }

    @Test func oneEntryIsFoundByItsName() {
        let found = list(of: 312).part(find: "T31", limit: 300)
        // t31, t310, t311 and t312
        #expect(found.listed == 4 && found.next == nil)
        #expect(found.text.contains("Table t310") && !found.text.contains("Table t30\n"))
        let none = list(of: 312).part(find: "zebra", limit: 300)
        #expect(none.listed == 0)
        #expect(none.text.contains("Nothing here has “zebra” in its name. Without find: 312 tables."))
        #expect(list(of: 3).part(from: 9).text.contains("There is no entry 9: the last one is 3."))
        #expect(!list(of: 3).part().text.contains("Listed here"))
    }

    /// An entry that is longer than a part does not keep the next ones away.
    @Test func anEntryThatIsTooLongIsCut() {
        let long = String(repeating: "x", count: 500)
        let facts = TabFacts([], [.init(.table, "a") { long }, .init(.table, "b") { "Table b" }])
        let first = facts.part(limit: 100)
        #expect(first.listed == 1 && first.next == 2)
        #expect(first.text.contains("(cut after 100 of 500 characters)"))
        #expect(facts.part(from: 2, limit: 100).text.contains("Table b"))
    }

    // MARK: Tables and queries

    private static let users = TableDetail(
        ref: TableRef(name: "users"),
        columns: [
            ColumnInfo(name: "id", declaredType: "INTEGER", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: "email", declaredType: "TEXT", isNullable: true, defaultValue: "'none@example.com'", isPrimaryKey: false),
        ],
        indexes: [], foreignKeys: []
    )

    @Test func aTable() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT", columns: ["id", "email"], rows: [[.int(1), .text("ann@example.com")], [.int(2), .text("lee@example.com")]]),
        ], tableDetail: Self.users)
        let session = session(on: connection)
        let table = TableTabState(object: SchemaObject(kind: .table, name: "users"))
        table.filterClause = "email = 'ann@example.com'"
        table.load(session: session, catalog: SchemaCatalog(session: session))
        try await DiagramServer.wait { table.detailLoaded && table.buffer.state == .complete }
        table.stageEdit(row: 0, column: 1, text: "new@example.com")
        let calls = connection.log.calls.count

        let kept = text(TabFacts(table, masked), masked)
        #expect(kept.hasPrefix("The rows of the table users."))
        #expect(kept.contains("Loaded: 2 rows."))
        #expect(kept.contains("id INTEGER, primary key") && kept.contains("email TEXT"))
        #expect(kept.contains("Staged and not saved yet: 1 changed rows. Changed columns: email."))
        #expect(kept.contains(TabReader.withoutRows))
        #expect(!kept.contains("example.com"), "\(kept)")

        let open = text(TabFacts(table, everything), everything)
        #expect(open.contains("Row 1: id = 1; email = ann@example.com"))
        // Its default and what is typed into a cell are given to nobody.
        #expect(!open.contains("none@example.com") && !open.contains("new@example.com"))
        #expect(connection.log.calls.count == calls)
    }

    @Test func rowsStopWhereAQueryOfTheAssistantStops() async {
        let rows = await buffer(["n"], (0..<250).map { [.int(Int64($0))] })
        let entries = TabFacts.rows(of: rows, everything)
        #expect(entries.count == QueryToolExecutor.sampleLimit)
        #expect(everything.note(onRows: rows.rowCount) == ["The first 100 of the 250 loaded rows are given."])
        #expect(TabFacts.rows(of: rows, masked).isEmpty)
    }

    private struct Approve: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    @Test func theResultsBesideAQuery() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT email", columns: ["email"], rows: [[.text("ann@example.com")]]),
            .fails("UPDATE", with: DriverError.queryFailed(message: "no such value 'lee@example.com'", code: nil)),
        ])
        let document = EditorDocument(title: "One", text: "SELECT email FROM users; UPDATE users SET email = 'lee@example.com' WHERE id = 1;")
        #expect(text(TabFacts(document, masked)).contains("Nothing was run here since the tab was opened."))
        document.run(.all, on: session(on: connection), presenter: Approve())
        try await DiagramServer.wait { !document.isRunning && document.results.count == 2 }

        let kept = text(TabFacts(document, masked), masked)
        // Nothing was looked up for this text, so nothing tells that the label
        // is the name of a column.
        #expect(kept.contains("Columns: NAME_1"), "\(kept)")
        #expect(kept.contains("It failed: "))
        #expect(!kept.contains("example.com"), "\(kept)")
        #expect(kept.contains("Words such as VALUE_1 and NAME_1 stand for"))
        #expect(text(TabFacts(document, everything)).contains("UPDATE users SET email = 'lee@example.com'"))
    }

    /// Without an alias a label is the text of its expression.
    @Test func theLabelsOfExpressions() async throws {
        let labels = ["email", "email = 'ann@example.com'", "count(*)", "ann", "open"]
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT email", columns: labels, rows: [[.text("a"), .int(1), .int(1), .text("ann"), .text("open")]]),
        ])
        let sql = "SELECT email, email = 'ann@example.com', count(*), 'ann', 'open' FROM users"
        let document = EditorDocument(title: "One", text: sql)
        document.run(.all, on: session(on: connection), presenter: Approve())
        try await DiagramServer.wait { !document.isRunning && document.results.count == 1 }

        let reader = TabReader(names: ["users", "email"], language: .sql(.mysql))
        let kept = text(TabFacts(document, reader), reader)
        #expect(kept.contains("Statement: SELECT email, email = 'VALUE_1', count(*), 'VALUE_2', 'VALUE_3' FROM users"), "\(kept)")
        // The same value is the same word in both.
        #expect(kept.contains("Columns: email") && kept.contains("\"email = 'VALUE_1'\"") && kept.contains("\"count(*)\""), "\(kept)")
        #expect(!kept.contains("ann") && !kept.contains("open"), "\(kept)")
        #expect(text(TabFacts(document, everything)).contains("\"email = 'ann@example.com'\""))
    }

    /// A value made of words of the language alone looks like an expression.
    /// Only one that the masked statement still has is given.
    @Test(arguments: [
        ("SELECT 'order (open)' FROM users", "order (open)", "(an expression)"),
        ("SELECT 'order (open)', open FROM users", "order (open)", "(an expression)"),
        ("SELECT 'count(*)', count(*) FROM users", "count(*)", "(an expression)"),
        ("SELECT 'order (ann@example.com)' FROM users", "order (ann@example.com)", "(an expression)"),
        ("SELECT 'open' 'order (open)", "order (open)", "(an expression)"),
        ("SELECT count(*) FROM users", "count(*)", "count(*)"),
        ("SELECT max(41) FROM users", "max(41)", "max(VALUE_1)"),
    ])
    func aLabelThatCanBeAValue(sql: String, label: String, expected: String) {
        let reader = TabReader(names: ["users"], language: .sql(.mysql)), statements = reader.statements(knowing: [])
        let given = statements.masked(sql)
        #expect(reader.label(label, knowing: [], statements, of: sql, given: given) == expected, "\(given)")
    }

    /// A password is in no answer, whatever is allowed.
    @Test func aPasswordInAStatementIsNeverGiven() {
        let statement = "ALTER USER ann PASSWORD 'zq-918273'"
        #expect(!everything.own(statement).contains("918273"))
        #expect(!masked.own(statement).contains("918273"))
        let script = TabReader(names: [], language: .script, access: TabAccess(keepsOwnText: true))
        #expect(!script.own("db.createUser({user: 'ann', pwd: 'zq-918273'})").contains("918273"))
        #expect(script.own("db.people.find({age: 41})") == "db.people.find({age: 41})")
        #expect(!everything.words("the password is zq-918273").contains("918273"))
        #expect(!everything.error("password zq-918273 is wrong").contains("918273"))
    }

    @Test func aPlan() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["id", "parent", "notused", "detail"], rows: [[.int(2), .int(0), .int(0), .text("SCAN users")]]),
        ])
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM users WHERE email = 'ann@example.com'")
        document.explain(on: session(on: connection), objects: [SchemaObject(kind: .table, name: "users")])
        try await DiagramServer.wait { !document.isRunning }
        let calls = connection.log.calls.count

        let whole = TabFacts(document, masked)
        #expect(text(whole).contains("The plan of a statement on SQLite."))
        #expect(text(whole).contains("The statement was not run"))
        #expect(text(whole).contains("Step 1: SCAN"))
        #expect(!text(whole).contains("example.com"))
        let plan = try #require(document.results.last)
        document.pane.selectedSteps[plan.id] = 0
        #expect(text(TabFacts(document, masked)).contains("Selected: step 1."))
        #expect(connection.log.calls.count == calls)
    }

    /// The facts of a plan as the server sends it.
    private func facts(
        ofPlan document: String, _ statement: String, driver: DriverID = .mysql, isOwn: Bool = true, finding: PlanSummary.Finding? = nil,
        _ reader: TabReader? = nil
    ) async throws -> TabFacts {
        let raw = RawPlan(
            format: try #require(PlanReader.format(of: driver)), columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(document)]]
        )
        var plan = PlanResult(statement: statement, session: session(on: RecordedConnection(matching: .contains)))
        plan.reading = await PlanResult.read(raw, statement: statement, objects: [SchemaObject(kind: .table, name: "users")], driver: driver)
        guard case .plan(var summary, let outline)? = plan.reading else { throw DriverError.notConnected }
        if let finding { summary.finding = finding }
        plan.reading = .plan(summary, outline)
        return TabFacts(plan, ResultBuffer(), step: nil, isOwn: isOwn, reader ?? masked)
    }

    /// A read of 30 ms below a step of 100 ms, as MySQL answers from 9.5 on.
    private func measured(_ operation: String, _ type: String, condition: String, beside: String = "") -> String {
        """
        {"json_schema_version": "2.1", "query_plan": {"operation": "\(operation)", "access_type": "\(type)", \(beside)\
        "condition": "\(condition)", "actual_rows": 1, "actual_loops": 1, "actual_first_row_ms": 1, "actual_last_row_ms": 100, \
        "estimated_rows": 10, "estimated_total_cost": 900, "inputs": [{"operation": "Table scan on users", "access_type": "table", \
        "schema_name": "shop", "table_name": "users", "actual_rows": 1000, "actual_loops": 1, "actual_first_row_ms": 1, \
        "actual_last_row_ms": 30, "estimated_rows": 1000, "estimated_total_cost": 800}]}}
        """
    }

    /// MySQL writes the condition into the name of its step, and the app says
    /// that name for a step it has no words for.
    @Test func theHeaviestStepIsAFilter() async throws {
        let condition = "(users.note like '%ann@example.com%')", statement = "SELECT * FROM users WHERE note LIKE '%ann@example.com%'"
        let plan = measured("Filter: \(condition)", "filter", condition: condition)
        for (reader, isOwn) in [(masked, true), (masked, false), (everything, false)] {
            let said = text(try await facts(ofPlan: plan, statement, isOwn: isOwn, reader))
            #expect(said.contains("The step Filter took") && said.contains("70% of the plan"), "\(said)")
            #expect(said.contains("Step 1: Filter"), "\(said)")
            #expect(said.contains("condition: (users."), "\(said)")
            #expect(said.contains("Step 2, below step 1: Table scan on shop.users"), "\(said)")
            #expect(!said.contains("example.com"), "\(said)")
        }
    }

    /// MySQL writes the bounds of a range without quotes: `open` is a word of
    /// SQL, and `parcel` the name of a column.
    @Test(arguments: ["open", "parcel"])
    func theBoundsOfARangeAreKeptBack(value: String) async throws {
        let bounds = "(\(value) <= state)", names = ["users", "state", "parcel"]
        let plan = measured(
            "Index range scan on users using state over \(bounds)", "index", condition: "(users.state >= '\(value)')",
            beside: "\"ranges\": [\"\(bounds)\"], "
        )
        for keepsOwnText in [false, true] {
            for isOwn in [true, false] {
                let access = TabAccess(givesRows: keepsOwnText, keepsOwnText: keepsOwnText)
                let reader = TabReader(names: names, language: .sql(.mysql), access: access)
                let said = text(try await facts(ofPlan: plan, "SELECT * FROM users WHERE state >= :a", isOwn: isOwn, reader))
                #expect(said.contains("ranges: (kept back)"), "\(said)")
                #expect(said.contains("condition: (users.state >= 'VALUE_"), "\(said)")
                #expect(!said.contains(value), "\(said)")
            }
        }
    }

    /// A `;` hides where a statement ends, so all words of it are left out,
    /// also the one the condition is read behind.
    @Test func aConditionComesWithoutTheWordItIsReadBehind() {
        let statements = masked.statements(knowing: ["note"])
        #expect(statements.masked(condition: "(users.note = 5)") == "(users.note = VALUE_1)")
        for condition in ["(note = 5; note)", "(note = 5", "note ; note"] {
            let sent = statements.masked(condition: condition)
            #expect(!sent.contains("WHERE") && !sent.contains("5"), "\(sent)")
            #expect(condition.first == "(" ? sent.first == "(" : sent.first == "n" || sent.hasPrefix("NAME_"), "\(sent)")
        }
    }

    /// A name no reader knows, with the value in the middle of it and as a
    /// number of its own.
    @Test func aStepOfANewerServer() async throws {
        let beside = "\"probe_value\": 918273, \"pages_accessed\": 12, "
        for name in ["Shelf scan of zq918273 on users", "Index skip scan on users using note over zq918273 < note", "zq918273"] {
            let plan = measured(name, "shelf", condition: "(users.note = 'zq918273')", beside: beside)
            let said = text(try await facts(ofPlan: plan, "SELECT * FROM users WHERE note = 'zq918273'"))
            #expect(!said.contains("918273"), "\(said)")
            #expect(said.contains("Step 1: ") && said.contains("pages_accessed: 12"), "\(said)")
        }
        let skip = measured("Index skip scan on users using note over 40 < note", "index", condition: "(40 < note)")
        #expect(text(try await facts(ofPlan: skip, "SELECT note FROM users WHERE note > 40")).contains("Step 1: Index skip scan"))
        let word = measured("Index skip scan on records using key over new < note", "index", condition: "('new' < note)")
        let said = text(try await facts(ofPlan: word, "SELECT note FROM users WHERE note > 'new'"))
        #expect(said.contains("Step 1: Index skip scan on records using key") && !said.contains("over new"), "\(said)")
    }

    /// An alias is a word of the statement. Whoever gets that without its
    /// words gets the plan without it, and the same word for it in both.
    @Test func theAliasesOfAPlan() async throws {
        let plan = measured("Filter: (annex.note = 'zq918273')", "filter", condition: "(annex.note = 'zq918273')")
            .replacingOccurrences(of: "\"table_name\": \"users\"", with: "\"table_name\": \"users\", \"alias\": \"annex\"")
        let statement = "SELECT * FROM users annex WHERE annex.note = 'zq918273'"
        let kept = try await facts(ofPlan: plan, statement), said = text(kept)
        #expect(said.contains("Statement: SELECT * FROM users NAME_1 WHERE NAME_1.NAME_2 = 'VALUE_1'"), "\(said)")
        #expect(said.contains("on shop.users as NAME_1") && said.contains("condition: (NAME_1.NAME_2 = 'VALUE_1')"), "\(said)")
        #expect(!said.contains("annex") && kept.part(find: "annex").listed == 0)
        let whole = text(try await facts(ofPlan: plan, statement, everything))
        #expect(whole.contains(statement), "\(whole)")
        #expect(whole.contains("on shop.users as annex"), "\(whole)")
        #expect(whole.contains("condition: (annex."), "\(whole)")
    }

    /// The app tells the two sides of such a join apart by their aliases.
    @Test func theAliasesOfATableJoinedWithItself() async throws {
        func side(_ alias: String) -> String {
            """
            {"operation": "Table scan on \(alias)", "access_type": "table", "schema_name": "shop", "table_name": "users", "alias": "\(alias)", \
            "actual_rows": 1000, "actual_loops": 1, "actual_first_row_ms": 1, "actual_last_row_ms": 10, "estimated_rows": 1000, "estimated_total_cost": 100}
            """
        }
        let plan = """
            {"json_schema_version": "2.1", "query_plan": {"operation": "Inner hash join (annex.id = bravo.id)", "access_type": "join", \
            "join_type": "inner join", "join_algorithm": "hash", "hash_condition": ["(annex.id = bravo.id)"], "actual_rows": 1000, \
            "actual_loops": 1, "actual_first_row_ms": 20, "actual_last_row_ms": 200, "estimated_rows": 1000, "estimated_total_cost": 900, \
            "inputs": [\(side("annex")), \(side("bravo"))]}}
            """
        let statement = "SELECT * FROM users annex JOIN users bravo ON annex.id = bravo.id"
        let whole = text(try await facts(ofPlan: plan, statement, everything))
        #expect(whole.contains("Joining users (annex) and users (bravo)"), "\(whole)")
        let kept = text(try await facts(ofPlan: plan, statement))
        #expect(kept.contains("Joining users (NAME_1) and users (NAME_2)"), "\(kept)")
        #expect(!kept.contains("annex") && !kept.contains("bravo"), "\(kept)")
    }

    /// The alias is one of the app's own words too, which stay.
    @Test func aShortAliasLeavesTheSentenceOfTheAppWhole() async throws {
        let document = measured("Filter: (a.note = 'zq918273')", "filter", condition: "(a.note = 'zq918273')")
            .replacingOccurrences(of: "\"table_name\": \"users\"", with: "\"table_name\": \"users\", \"alias\": \"a\"")
        let statement = "SELECT * FROM users a WHERE a.note = 'zq918273'"
        func said(_ finding: PlanSummary.Finding, _ reader: TabReader) async throws -> String {
            text(try await facts(ofPlan: document, statement, finding: finding, reader))
        }
        let index = PlanSummary.Finding.buildsTemporaryIndex(on: "a", columns: [])
        let kept = try await said(index, masked), whole = try await said(index, everything)
        #expect(kept.contains(" builds a temporary index on NAME_1 for this statement."), "\(kept)")
        #expect(whole.contains(" builds a temporary index on a for this statement."), "\(whole)")
        let join = PlanWork.joining("users (a)", "users")
        let standout = PlanStandout(finding: .heaviest(join, share: 0.5, isApproximate: false), basis: .cost, total: 900)
        let joined = try await said(.standsOut(standout), masked)
        #expect(joined.contains("Joining users (NAME_1) and users takes"), "\(joined)")
        let step = try await said(.unknownStep("Filter: (a.note = 'zq918273')"), masked)
        #expect(step.contains("This plan has a step BerryDB does not know: Filter"), "\(step)")
        #expect(!step.contains("918273"), "\(step)")
    }

    /// The statement is one that the user did not write.
    @Test func aQueryInPlaceOfAWriteIsExplainedWithoutAPlanToo() {
        var plan = PlanResult(statement: "SELECT * FROM users", session: session(on: RecordedConnection(matching: .contains)))
        let reason = "The user asked for the plan of a write."
        #expect(!text(TabFacts(plan, ResultBuffer(), step: nil, masked)).contains(reason))
        plan.standsForWrite = true
        #expect(text(TabFacts(plan, ResultBuffer(), step: nil, masked)).contains(reason))
        plan.reading = .noSteps
        #expect(text(TabFacts(plan, ResultBuffer(), step: nil, masked)).contains(reason))
    }

    /// Where a value ends is not known, so none of the plan is given.
    @Test func aPlanWhoseValuesCannotBeTold() async throws {
        let plan = measured("Filter: (users.note = 'ann)", "filter", condition: "(users.note = 'ann)")
        let said = text(try await facts(ofPlan: plan, "SELECT * FROM users WHERE note = 'ann'"))
        #expect(said.contains("The plan is not given: nothing tells where the values in one of its conditions end."))
        #expect(!said.contains("Step 1") && !said.contains("ann"), "\(said)")
    }

    // MARK: Diagrams

    @Test func aDiagram() async throws {
        let server = DiagramServer.shop()
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.diagramConnections = DiagramServer.connections()
        vm.diagramReader = DiagramReader(connections: vm.diagramConnections, limit: .seconds(600))
        vm.session = server.session(driver: .postgres)
        vm.openDiagram(of: DiagramServer.object("orders"))
        guard case .diagram(let diagram)? = vm.activeTab else { throw DriverError.notConnected }
        #expect(text(TabFacts(diagram, masked)).contains("Nothing is loaded yet"))
        try await DiagramServer.wait { diagram.reading != nil }
        let model = try #require(diagram.reading?.model)
        // Those on the connection the person works with.
        func ownCalls() -> Int { server.calls.count { $0.connection == DiagramServer.own } }
        let calls = ownCalls()

        let whole = TabFacts(diagram, masked)
        let said = text(whole)
        #expect(said.contains("A diagram of the table public.orders and the tables next to it"))
        #expect(said.contains("It has 4 tables and "))
        #expect(said.contains("customer_id refers to public.customers (id)"))
        // One text form: a table reads here as in the text of the diagram.
        let written = PlainTextWriter.text(of: model, detail: .all).text
        #expect(whole.entries.count == 4)
        for entry in whole.entries { #expect(written.contains(entry.text())) }
        #expect(whole.entries.first?.name == "public.orders")
        #expect(whole.part(find: "Public.Customers").listed == 1)

        let customers = try #require(model.tables.first { $0.ref.name == "customers" }?.id)
        diagram.selection = .table(customers)
        var board = DiagramBoard()
        board.notes = [.init(text: "ask ann@example.com", table: customers, place: .zero)]
        diagram.document.board = board
        let selected = TabFacts(diagram, masked)
        #expect(selected.summary.contains("Selected: the table public.customers."))
        #expect(selected.entries.filter { $0.kind == .table }.first?.name == "public.customers")
        // A note is a person's own words.
        #expect(!text(selected).contains("example.com"))
        #expect(text(TabFacts(diagram, everything)).contains("Note about the table public.customers: ask ann@example.com"))

        // A plan is drawn over the tables, and what is given stays theirs.
        #expect(!text(selected).contains("planned"))
        let table = TableDesign(name: "orders", database: "public", columns: [ColumnDesign(name: "id", type: "integer")])
        var edited = table
        edited.columns.append(ColumnDesign(name: "parcel", type: "text"))
        diagram.show(DiagramPlan(original: SchemaDesign(tables: [table]), edited: SchemaDesign(tables: [edited]), driver: .postgres))
        let planned = TabFacts(diagram, everything)
        #expect(text(planned).contains("planned on it and not applied"))
        #expect(!text(planned).contains("parcel"))
        #expect(ownCalls() == calls)
        vm.disconnect()
    }

    @Test func aDiagramFromAText() {
        let mermaid = MermaidTabState(source: "erDiagram\n  users ||--o{ orders : has", title: "Mine")
        #expect(text(TabFacts(mermaid, everything)).contains("users ||--o{ orders : has"))
        #expect(!text(TabFacts(mermaid, masked)).contains("||--o{"))
    }

    // MARK: Designers

    @Test func aTableDesign() {
        let old = TableDesign(name: "users", columns: [ColumnDesign(name: "id", type: "INTEGER"), ColumnDesign(name: "email", type: "TEXT")])
        let draft = TableDesignDraft(old)
        #expect(text(TabFacts(draft, statements: [], review: AlterationReview(), masked)).contains("Nothing is changed"))
        draft.design.columns.removeLast()
        draft.design.columns.append(ColumnDesign(name: "state", type: "TEXT", defaultValue: "'ann@example.com'"))

        let statements = ["ALTER TABLE users ADD COLUMN state TEXT DEFAULT 'ann@example.com'"]
        let review = AlterationReview(droppedColumns: ["email"])
        let said = text(TabFacts(draft, statements: statements, review: review, masked))
        #expect(said.contains("Added: 1 column, state."))
        #expect(said.contains("Removed: 1 column, email."))
        #expect(said.contains("Deletes these columns with their values: email."))
        #expect(said.contains("Statement that would run, and has not: ALTER TABLE users ADD COLUMN"))
        #expect(!said.contains("example.com"), "\(said)")
        #expect(text(TabFacts(draft, statements: statements, review: review, everything)).contains("DEFAULT 'ann@example.com'"))
    }

    @Test func theChecksAndIndexesOfATableDesign() {
        var old = TableDesign(name: "users", columns: [ColumnDesign(name: "email", type: "TEXT")])
        var unread = CheckDesign(name: "hidden")
        unread.isRead = false
        old.checks = [unread]
        old.indexes = [IndexDesign(name: "by_email", columns: ["email"])]
        old.indexes[0].extras = ["INVALID"]
        let draft = TableDesignDraft(old)
        draft.design.checks?.append(CheckDesign(name: "known", condition: "email <> 'ann@example.com'"))
        let said = text(TabFacts(draft, statements: [], review: AlterationReview(), masked))
        #expect(said.contains("Added: 1 check, known."))
        #expect(said.contains("Check known: email <>"), "\(said)")
        #expect(said.contains("Check hidden, whose condition could not be read"))
        #expect(said.contains("Index by_email on (email), incomplete and used by no query"))
        #expect(!said.contains("example.com"), "\(said)")
    }

    /// The assistant can be off for the connection on the other side.
    @Test func aComparisonOfSchemasIsNotGiven() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openTool(.compareSchemas)
        let answer = try #require(vm.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true)))
        #expect(answer.kind == "tool")
        #expect(answer.facts.contains("Neither they nor what differs is given here."))
        #expect(!vm.hasAskableTab)
    }

    /// Nor is a baseline, which can be the schema of such a connection.
    @Test func aSchemaBaselineIsNotGiven() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("schemaBaseline")
        let answer = try #require(vm.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true)))
        #expect(answer.kind == "tool")
        #expect(answer.facts.contains("Neither it nor what differs from it is given here."))
        #expect(!vm.hasAskableTab)
    }

    /// No name of an account goes to the assistant.
    @Test func aComparisonOfUsersIsNotGiven() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("access-compare")
        let answer = try #require(vm.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true)))
        #expect(answer.kind == "tool")
        #expect(answer.facts.contains("Neither they nor what differs is given here."))
        #expect(!vm.hasAskableTab)
    }

    /// Before a table is chosen nothing tells names from a row of data.
    @Test func aFileToImport() async throws {
        #expect(text(TabFacts(nil as ImportCSVModel?, masked)).contains("No file is chosen yet."))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-facts-\(UUID().uuidString).csv")
        try "ann@example.com,41\nlee@example.com,38\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let model = ImportCSVModel(driver: .sqlite)
        model.open(file)
        await model.reading?.value
        for reader in [masked, everything] {
            let said = text(TabFacts(model, reader))
            #expect(said.contains(file.lastPathComponent) == reader.keepsOwnText)
            #expect(said.contains("File: (kept back: ") == !reader.keepsOwnText)
            #expect(!said.contains(file.deletingLastPathComponent().path))
            #expect(said.contains("No table is chosen yet."))
            #expect(!said.contains("example.com"), "\(said)")
        }
    }

    /// A new table takes its name from the file and those of its columns from
    /// the first row, which can be one of data.
    @Test func aFileForANewTable() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-facts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("zqclients.csv")
        try "Zqann,Zqhanoi\nZqlee,Zqhue\n".write(to: file, atomically: true, encoding: .utf8)
        let model = ImportCSVModel(driver: .sqlite)
        model.open(file)
        await model.reading?.value
        model.chooseNewTable(schemas: [])
        let table = try #require(model.newTable)
        await table.profiling?.value
        #expect(model.hasHeader && model.targets == ["Zqann", "Zqhanoi"])
        for reader in [masked, everything] {
            let said = text(TabFacts(model, reader))
            #expect(said.contains("Goes to a new table, which is made with the import"), "\(said)")
            #expect(said.contains("of the file goes to a new column"), "\(said)")
            for value in ["zqann", "zqhanoi"] { #expect(!said.localizedCaseInsensitiveContains(value), "\(said)") }
            #expect(said.contains("zqclients") == reader.keepsOwnText, "\(said)")
        }

        model.hasHeader = true
        #expect(text(TabFacts(model, masked)).contains("Column Zqann of the file goes to Zqann"))
    }

    /// One field with the name of a table column does not make the row one of
    /// names. DynamoDB takes the others for new attributes.
    @Test(arguments: [DriverID.postgres, .dynamodb])
    func aRowOfDataWithTheNameOfAColumn(driver: DriverID) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-facts-\(UUID().uuidString).csv")
        try "7,Status,zqann\n8,open,zqlee\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let model = ImportCSVModel(driver: driver)
        model.open(file)
        await model.reading?.value
        let status = ColumnInfo(name: "status", declaredType: "TEXT", isNullable: true, defaultValue: nil, isPrimaryKey: false)
        await model.choose(SchemaObject(kind: .table, name: "users")) { _ in ImportTarget(columns: [status]) }
        #expect(model.hasHeader && !model.isHeaderChosen)
        for reader in [masked, everything] {
            let said = text(TabFacts(model, reader))
            #expect(said.contains("Column status of the file goes to status") && said.contains("number 3"), "\(said)")
            #expect(!said.contains("zqann"), "\(said)")
        }

        model.hasHeader = true
        #expect(text(TabFacts(model, masked)).contains("Column zqann of the file"))
        model.hasHeader = false
        #expect(!text(TabFacts(model, everything)).contains("zqann"))
    }

    // MARK: Stores without SQL

    @Test func aQueryOfADocumentStore() {
        let reader = TabReader(names: ["people"], language: .script)
        let shell = MongoShellTabState(title: "Shell", text: "db.people.find()")
        #expect(text(TabFacts(shell, reader)).contains("Nothing was run here since the tab was opened."))
        let elastic = ElasticsearchQueryTabState(title: "Search", rawJSON: "{}")
        let facts = TabFacts(oneResult: elastic.buffer, of: elastic.rawJSON, engine: "Elasticsearch", wasRun: false, refusal: nil, reader)
        #expect(text(facts) == "A query of Elasticsearch.\nNothing was run here since the tab was opened.")
        let refused = TabFacts(
            oneResult: elastic.buffer, of: elastic.rawJSON, engine: "Elasticsearch", wasRun: true, refusal: "unexpected 'ann@example.com'", reader
        )
        #expect(text(refused).contains("It was not sent: ") && !text(refused).contains("example.com"))
    }

    private static let script = #"db.users.aggregate([{ $project: { zq918273: "$email" } }])"#

    private func ranShell(answering documents: [BerryDocument]) async throws -> MongoShellTabState {
        let connection = GateTestDataSourceConnection(documents: documents)
        let session = DataSourceSession(
            profileID: nil, isProduction: false, connection: connection, kind: .document,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "MongoDB", displayName: "test"
        )
        let shell = MongoShellTabState(title: "Shell", text: Self.script)
        shell.run(session: session, applyWrites: { DataSourceBatchOutcome(succeeded: $0.count, outcome: .succeeded) })
        for _ in 0..<15_000 where shell.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!shell.isRunning)
        #expect(shell.results.count == 1)
        return shell
    }

    /// `$project` names a field as the statement says, `$arrayToObject` takes
    /// the names from values.
    @Test(arguments: ["zq918273", "ann@example.com"])
    func theFieldsOfADocumentStoreCanBeValues(field: String) async throws {
        let documents: [BerryDocument] = [.object([("_id", .int(1)), (field, .int(2))])]
        let masked = TabReader(names: ["users"], language: .script)
        let everything = TabReader(names: ["users"], language: .script, access: TabAccess(givesRows: true, keepsOwnText: true))

        let shell = try await ranShell(answering: documents)
        let ofShell = text(TabFacts(shell, masked))
        #expect(!ofShell.contains(field) && !ofShell.contains("zq918273"), "\(ofShell)")
        #expect(ofShell.contains("Fields: 2, their names are kept back"))
        #expect(text(TabFacts(shell, everything)).contains("Fields: \(TabFacts.names(["_id", field]))"))

        let buffer = DataSourceResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.items(documents))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        func query(_ reader: TabReader) -> String {
            text(TabFacts(oneResult: buffer, of: "{}", engine: "Elasticsearch", wasRun: true, refusal: nil, reader))
        }
        let ofQuery = query(masked)
        #expect(!ofQuery.contains(field) && ofQuery.contains("Loaded: 1 document."), "\(ofQuery)")
        #expect(query(everything).contains("Field \(TabFacts.name(field))"))
        let edited = TabFacts(oneResult: buffer, of: "{}", ran: "[]", engine: "Elasticsearch", wasRun: true, refusal: nil, everything)
        #expect(text(edited).contains(TabFacts.isOfEarlierText) && !query(everything).contains(TabFacts.isOfEarlierText))
    }

    /// Its fields are to a collection what columns are to a table, and no
    /// statement made them.
    @Test func theFieldsOfACollection() async {
        let state = CollectionTabState(ref: CollectionRef(name: "users"), kind: .document, connection: GateTestDataSourceConnection())
        state.buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.items([.object([("nickname", .string("ann@example.com"))])]))
            continuation.finish()
        })
        await state.buffer.waitUntilFinished()
        let said = text(TabFacts(state, TabReader(names: ["users"], language: .script)))
        #expect(said.contains("Field nickname") && !said.contains("example.com"), "\(said)")
    }

    /// The sheet holds the document, and other versions of it after somebody
    /// else changed it.
    @Test func anOpenDocumentIsNamedWithoutItsValues() {
        let state = CollectionTabState(ref: CollectionRef(name: "people"), kind: .document, connection: GateTestDataSourceConnection())
        let reader = TabReader(names: ["people"], language: .script)
        #expect(!text(TabFacts(state, reader)).contains("being edited"))
        state.isEditingDocument = true
        #expect(text(TabFacts(state, reader)).contains("What the sheet shows is not given."))
    }

    @Test func aCollection() async {
        let state = CollectionTabState(ref: CollectionRef(name: "people"), kind: .document, connection: GateTestDataSourceConnection())
        state.filterText = #"{"email": "ann@example.com"}"#
        let reader = TabReader(names: ["people"], language: .script)
        let typed = text(TabFacts(state, reader))
        #expect(typed.contains("The documents of the collection people."))
        #expect(typed.contains("Filter typed and not applied yet: ") && !typed.contains("example.com"), "\(typed)")

        state.run()
        await state.buffer.waitUntilFinished()
        let applied = text(TabFacts(state, reader))
        #expect(applied.contains("\nFilter: ") && !applied.contains("not applied yet"), "\(applied)")
        #expect(!applied.contains("example.com"), "\(applied)")

        state.filterText = ""
        #expect(text(TabFacts(state, reader)).contains("The filter field was emptied and not applied yet."))
    }

    /// The names and values a request and its items hold are of the data. The
    /// table is one of the sidebar.
    @Test func theRequestsOfDynamoDB() async {
        let item = DynamoDBTabFixture.item(1, ["zqnick": .string("zqann")])
        let fixture = DynamoDBTabFixture([DynamoDBTabFixture.page([item], next: item, read: 7), DynamoDBTabFixture.refusal("Throttled")])
        let masked = TabReader(names: ["orders"], language: .script)
        let own = TabReader(names: ["orders"], language: .script, access: TabAccess(keepsOwnText: true))
        let everything = TabReader(names: ["orders"], language: .script, access: TabAccess(givesRows: true, keepsOwnText: true))
        #expect(text(TabFacts(fixture.state, masked)).contains("Nothing was run here since the tab was opened."))

        await fixture.query()
        #expect(!text(TabFacts(fixture.state, own)).contains(TabFacts.isOfEarlierText))
        fixture.state.form.partitionText = "zqlee"
        let kept = text(TabFacts(fixture.state, masked))
        #expect(kept.contains("a Query of the table orders, with 1 item."), "\(kept)")
        #expect(kept.contains("There are more items") && kept.contains("The request is kept back."), "\(kept)")
        #expect(kept.contains(TabFacts.isOfEarlierText), "\(kept)")
        #expect(!kept.contains("zq") && !kept.contains("customer"), "\(kept)")

        let withoutRows = text(TabFacts(fixture.state, own))
        #expect(withoutRows.contains("zqlee") && withoutRows.contains("Attribute zqnick"), "\(withoutRows)")
        #expect(!withoutRows.contains("zqann") && withoutRows.contains(TabReader.withoutRows), "\(withoutRows)")
        #expect(text(TabFacts(fixture.state, everything)).contains("zqnick = zqann"))

        await fixture.query()
        #expect(text(TabFacts(fixture.state, masked)).contains("The last request failed: "))
    }

    /// Without the keys a filled form makes no request, and no field of it is
    /// missing.
    @Test func aFormOfATableWithoutKeys() async {
        let fixture = DynamoDBTabFixture(detailsFailures: [DriverError.connectionFailed("slow")])
        fixture.state.form.partitionText = "c1"
        #expect(text(TabFacts(fixture.state, everything)).contains("The request is not complete."))
        await fixture.state.loadDetails(of: "orders", on: fixture.session)
        let said = text(TabFacts(fixture.state, everything))
        #expect(said.contains("The keys of the table could not be read") && !said.contains("not complete"), "\(said)")
    }

    /// The session of DynamoDB takes SQL, in which nothing would find the
    /// password of a request.
    @Test func aRequestIsReadAsJSON() throws {
        let workspace = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-facts-\(UUID().uuidString).sqlite")
        let json = #"{"Operation": "PutItem", "TableName": "users", "Item": {"password": {"S": "hunter2"}}}"#
        let tab = WorkspaceTab.dynamoDBQuery(DynamoDBQueryTabState(json: json))
        let reader = workspace.tabReader(TabAccess(keepsOwnText: true), for: tab)
        let said = text(workspace.facts(of: tab, reader))
        #expect(said.contains("typed as JSON") && !said.contains("hunter2"), "\(said)")
        #expect(workspace.snapshot(of: tab) == nil && tab.kindName == "dynamoDBQuery")
    }

    // MARK: Tools

    /// The statements of others are masked for a reader that may see all of
    /// the person's own.
    @Test func theActivityOfAServer() async {
        #expect(text(TabFacts(nil as ProcessListModel?, everything)).contains("Nothing is loaded yet."))
        let model = await SessionPlanTests.model([
            ProcessListStateTests.session(7), ProcessListStateTests.session(4242, query: "SELECT * FROM users WHERE email = 'ann@example.com'"),
        ])
        model.selection = ServerSessionKey(id: ServerSessionID(4242), start: "1766400000.25")
        for reader in [masked, everything] {
            let facts = TabFacts(model, reader)
            #expect(facts.summary.contains("Selected: session 4242."))
            #expect(facts.entries.first?.text().contains("SELECT * FROM users WHERE") == true)
            #expect(!text(facts).contains("example.com"), "\(text(facts))")
            // Who somebody is does not help to find out what is slow.
            #expect(!text(facts).contains("10.0.0.5"))
        }
    }

    private static func finding(_ schema: String, example: String? = nil) -> Insight {
        let detail = "users has no primary-key column." + (example.map { Insight.exampleMark + $0 } ?? "")
        return Insight(
            id: "schema.missing_pk.users", severity: .warning, category: .schema, title: "Table users has no primary key", detail: detail,
            targetNode: "table:\(schema).users", targetName: "users", targetSchema: schema, exampleSQL: example
        )
    }

    @Test func theInsights() {
        #expect(text(TabFacts(nil as ToolScreens.Insights?, masked)).contains("Nothing is loaded yet."))
        let example = "SELECT * FROM users WHERE email = 'ann@example.com'"
        var shown = ToolScreens.Insights(list: [Self.finding("app"), Self.finding("audit", example: example)], isLoading: false)
        shown.selectedPlace = shown.list[1].place
        // Two tables of one name have findings with one id.
        #expect(shown.selected?.table?.database == "audit")
        let facts = TabFacts(shown, masked)
        #expect(facts.summary.contains("Findings about recent queries: 0 critical, 2 warning, 0 info."))
        #expect(facts.entries.first?.text().contains("about the table audit.users") == true)
        #expect(!text(facts).contains("example.com"), "\(text(facts))")
        #expect(text(TabFacts(shown, everything)).contains(example))
    }

    /// What was worked out is not told as if the server had said it.
    @Test(arguments: [
        (Evidence(count: .exact, source: .catalog), "exact, from the catalog of the server"),
        (
            Evidence(count: .estimate, source: .definitionText),
            "estimated, from the text of a definition, which the app read and not the server"
        ),
        (Evidence(count: .estimate, source: .unknown), "estimated, from a source that this version of the app does not know"),
        (Evidence(count: .sample, source: .query, sampleKind: .pages), "worked out from a sample, from a query that read some of the rows"),
    ])
    func aFindingSaysHowItIsKnown(evidence: Evidence, words: String) {
        let place = SchemaAnnotation.Place(object: FoundThings.table("orders"))
        let finding = Finding(place: place, detail: .noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: false), evidence: evidence)
        let said = text(TabFacts(ToolScreens.Insights(findings: [finding], isLoading: false), masked))
        #expect(said.contains("evidence: \(words)\n"), "\(said)")
    }

    /// Requests hold the values of items and documents, which is not what is
    /// said of the history.
    @Test func theHistoryGivesNoRequest() {
        func entry(_ text: String) -> QueryHistoryEntry {
            QueryHistoryEntry(profileID: nil, sql: text, startedAt: Date(), durationMS: 3, status: "failed", errorMessage: "zqerror")
        }
        let request = entry(#"{"Operation": "PutItem", "TableName": "orders", "Item": {"id": {"S": "zqann"}}}"#)
        let said = text(TabFacts(history: [request, entry("SELECT 1")], hasMore: false, everything))
        #expect(!said.contains("zqann") && said.contains("SELECT 1"), "\(said)")
        #expect(said.contains("2 queries are listed") && said.contains(StoredRequest.note(1)), "\(said)")

        let ofStore = TabReader(names: [], language: .script, access: TabAccess(givesRows: true, keepsOwnText: true))
        let script = text(TabFacts(history: [entry("db.users.find({name: 'zqann'})")], hasMore: false, ofStore))
        #expect(!script.contains("zq") && script.contains(StoredRequest.note(1)), "\(script)")
    }

    @Test func theGraphExplorer() {
        let graph = StoredGraph.usersAndOrders
        #expect(text(TabFacts(ToolScreens.GraphExplorer(), masked)).contains("Nothing is loaded yet."))
        var shown = ToolScreens.GraphExplorer()
        shown.objects = GraphObject.all(in: graph)
        #expect(text(TabFacts(shown, masked)).contains("It lists 3 tables and 1 view."))
        #expect(text(TabFacts(shown, masked)).contains("Nothing is selected."))
        shown.selected = StoredGraph.id(.table, "app", "users")
        #expect(text(TabFacts(shown, masked)).contains("What depends on it is still being read."))
        shown.overview = TableGraphOverview(of: StoredGraph.id(.table, "app", "users"), in: graph)
        shown.impact = ImpactSimulator.Report(
            affectedTables: ["users", "orders"],
            affectedQueries: [.init(sql: "SELECT * FROM users WHERE email = 'ann@example.com'", frequency: 3)]
        )
        let facts = TabFacts(shown, masked)
        #expect(facts.entries.first?.text().contains("referred to or read by 1: app.orders") == true)
        #expect(facts.entries.first?.text().contains("Views of which it is not known what they read: 1.") == true)
        #expect(facts.summary.contains("Selected: the table app.users."))
        #expect(!text(facts).contains("procedures"))
        shown.listsRoutines = true
        #expect(text(TabFacts(shown, masked)).contains("Which functions, procedures and triggers use it is on the screen too"))
        #expect(text(facts).contains("Run 3 times: SELECT * FROM users WHERE NAME_1 = "))
        #expect(!text(facts).contains("example.com"))
        shown.impact = ImpactSimulator.Report(
            affectedTables: ["users"], affectedQueries: [.init(sql: #"{"Operation": "GetItem", "TableName": "users"}"#, frequency: 2)]
        )
        let ofRequest = text(TabFacts(shown, everything))
        #expect(!ofRequest.contains("GetItem") && ofRequest.contains(StoredRequest.note(1)), "\(ofRequest)")
        // The answer for one table is not taken for that of another.
        shown.selected = StoredGraph.id(.table, "audit", "users")
        #expect(!text(TabFacts(shown, masked)).contains("read by"))
    }

    @Test func theSchemaHistory() throws {
        #expect(text(TabFacts(ToolScreens.SchemaHistory(), masked)).contains("Nothing is loaded yet"))
        func column(_ type: String, _ value: String?) -> SchemaDefinition.Column {
            SchemaDefinition.Column(name: "email", type: type, nullable: true, defaultValue: value, primaryKey: false)
        }
        let before = SchemaDefinition(columns: [column("varchar(64)", nil)], indexes: [])
        let after = SchemaDefinition(columns: [column("text", "'ann@example.com'")], indexes: [])
        let at = Date(timeIntervalSince1970: 1_766_400_000)
        var detail = SchemaHistoryModel.Detail(markID: 2, object: nil)
        detail.groups.append([GraphReader.ChangeEntry(
            at: at, kind: .changed, database: "app", name: "users", objectKind: "table",
            diff: SchemaDefinition.diff(from: before, to: after), relation: nil
        )])
        detail.isLoading = false
        var marks = ([2, 1] as [Int64]).map { id in
            SchemaChangeRecord(
                id: id, profileID: UUID(), at: at, added: 0, changed: 1, removed: 0, relationsAdded: 0, relationsRemoved: 0, isAfterMove: id == 1
            )
        }
        marks.append(SchemaChangeRecord(
            id: 3, profileID: UUID(), at: at, added: 0, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0, routinesAdded: 2
        ))
        let shown = ToolScreens.SchemaHistory(marks: .loaded(marks), shown: marks, detail: detail)
        let said = text(TabFacts(shown, masked))
        #expect(said.contains("app.users, changed"))
        #expect(said.contains("changed column email: type from varchar(64) to text; default from none to "))
        #expect(said.contains("Another change, of "))
        #expect(said.contains(": 2 functions, procedures or triggers added, changed or no longer listed"))
        #expect(!said.contains("nothing counted"))
        #expect(said.components(separatedBy: "1 changed; before it the connection led to another database").count == 2, "\(said)")
        #expect(!said.contains("example.com"), "\(said)")
        #expect(text(TabFacts(shown, everything)).contains("'ann@example.com'"))

        // What happened to routines in the first record came after it.
        var first = SchemaHistoryModel.Detail(markID: 3, object: nil)
        first.isFirstRecord = true
        first.isLoading = false
        let began = text(TabFacts(ToolScreens.SchemaHistory(marks: .loaded(marks), shown: marks, detail: first), masked))
        #expect(began.contains("its tables and views were there when the app looked for the first time"), "\(began)")

        // Functions, procedures and triggers are counted and never named, not
        // even with everything given.
        let routine = RoutineID(kind: .procedure, name: "zq918273", database: "app")
        func version(_ id: Int64, _ setting: String) -> RoutineVersion {
            let facts = RoutineFacts(settings: [setting], events: [])
            return RoutineVersion(id: id, entry: RoutineEntry(id: routine, facts: facts, isRebuilt: false), firstSeen: at)
        }
        var ofRoutine = SchemaHistoryModel.Detail(markID: 3, object: nil, routine: routine)
        ofRoutine.routines = [RoutineChangeRow(RoutineChange(kind: .changed, before: version(1, "zq1"), after: version(2, "zq2")))]
        ofRoutine.isLoading = false
        let one = ToolScreens.SchemaHistory(marks: .loaded(marks), shown: [marks[2]], isOfOneRoutine: true, detail: ofRoutine)
        let told = text(TabFacts(one, everything))
        #expect(told.contains("Only the changes of one function, procedure or trigger are shown.") && !told.contains("zq"), "\(told)")
    }

    @Test func theAccountsOfADocumentStore() {
        let accounts = ToolScreens.Accounts(list: [DataSourceUserInfo(username: "ann", roles: ["readWrite"])])
        let said = text(TabFacts(accounts: accounts, everything))
        #expect(said.contains("User ann") && said.contains("Their roles are not given here."), "\(said)")
        #expect(!said.contains("readWrite"), "\(said)")
        #expect(!text(TabFacts(accounts: accounts, masked)).contains("ann"))
    }

    @Test func savedThings() {
        let sql = "SELECT * FROM users WHERE email = 'ann@example.com'"
        let history = [QueryHistoryEntry(
            profileID: nil, sql: sql, startedAt: Date(timeIntervalSince1970: 1_766_400_000), durationMS: 12, status: "failed",
            errorMessage: "no value 'ann@example.com'"
        )]
        let saved = [SavedQuery(profileID: nil, name: "Ann of ann@example.com", sql: sql)]
        let artifacts = [Artifact(profileID: UUID(), kind: .editorTab, title: "Ann of ann@example.com")]
        for facts in [TabFacts(history: history, hasMore: true, masked), TabFacts(savedQueries: saved, driver: { _ in .postgres }, masked), TabFacts(artifacts: artifacts, masked)] {
            #expect(!text(facts).contains("example.com"), "\(text(facts))")
            #expect(facts.entries.count == 1)
        }
        #expect(text(TabFacts(history: history, hasMore: true, masked)).contains("and there are older ones"))
        #expect(text(TabFacts(savedQueries: saved, driver: { _ in .postgres }, everything)).contains(sql))
        let backup = BackupFile(url: URL(fileURLWithPath: "/Users/ann/backups/shop.sql"), modified: Date(), isBundle: false)
        #expect(text(TabFacts(backups: [backup])).contains("Backup \"shop.sql\""))
        #expect(!text(TabFacts(backups: [backup])).contains("/Users/ann"))
    }

    /// The list has the queries saved for any connection too, and those can
    /// be in the language of another store.
    @Test func aSavedQueryOfAnotherLanguage() {
        let script = #"db.createUser({user: "ann", pwd: "zqpass", roles: []})"#
        let shared = SavedQuery(profileID: nil, name: "New account", sql: script)
        let request = SavedQuery(profileID: UUID(), name: "New item", sql: #" {"Operation": "PutItem", "Item": {"pwd": {"S": "zqpass"}}}"#)
        let own = SavedQuery(profileID: UUID(), name: "One", sql: "SELECT 1")
        let onSQL = text(TabFacts(savedQueries: [shared, request, own], driver: { $0.profileID == nil ? nil : .postgres }, everything))
        #expect(!onSQL.contains("zqpass") && onSQL.contains("SELECT 1"), "\(onSQL)")
        #expect(onSQL.contains("New account") && onSQL.contains("New item"), "\(onSQL)")
        #expect(onSQL.contains("it is for any connection") && onSQL.contains("it is no SQL"), "\(onSQL)")

        let ofStore = TabReader(names: [], language: .script, access: TabAccess(givesRows: true, keepsOwnText: true))
        let onStore = text(TabFacts(savedQueries: [shared], driver: { _ in .mongodb }, ofStore))
        #expect(onStore.contains("New account") && !onStore.contains("createUser"), "\(onStore)")
    }

    /// Without a saved profile the list shows the statements of every
    /// connection. The reader gets those of the open one alone.
    @Test func theHistoryOfAConnectionThatIsNotSaved() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let open = session(on: RecordedConnection(matching: .contains))
        vm.session = open
        let sink = StoreHistorySink(store: try #require(vm.store)), start = Date(timeIntervalSince1970: 1_766_400_000)
        let ran: [(profile: UUID?, session: UUID?, sql: String)] = [
            (UUID(), UUID(), "SELECT 'production'"), (UUID(), UUID(), "SELECT 'staging'"), (nil, UUID(), "SELECT 'another file'"),
            (nil, nil, "SELECT 'nobody knows'"), (nil, open.id, "SELECT 'this file'"),
        ]
        for (index, one) in ran.enumerated() {
            sink.record(ExecutedStatement(
                profileID: one.profile, sql: one.sql, startedAt: start.addingTimeInterval(Double(index)),
                duration: .milliseconds(1), status: .success, rowCount: 1, errorMessage: nil, sessionID: one.session
            ))
        }
        vm.refreshHistory(search: "")
        #expect(vm.historyEntries.count == 5)
        let facts = vm.facts(of: .tool(.history), everything), said = text(facts)
        #expect(facts.entries.count == 1 && said.contains("SELECT 'this file'"), "\(said)")
        for other in ["production", "staging", "another file", "nobody knows"] { #expect(!said.contains(other)) }
        #expect(said.contains("4 queries of other connections or earlier sessions, which are not given."))
        // Another file in the same window.
        vm.session = session(on: RecordedConnection(matching: .contains))
        #expect(vm.facts(of: .tool(.history), everything).entries.isEmpty)
    }

    // MARK: Every tab of a window

    @Test func everyToolSaysWhatItIsBeforeAnythingIsLoaded() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        for kind in WorkspaceToolKind.allCases {
            let facts = vm.facts(of: .tool(kind), masked)
            #expect(facts.summary.first?.isEmpty == false, "\(kind)")
        }
    }

    /// The assistant reads one screen for each tool, so a tool is never open
    /// in a window of its own and in a pane as well.
    @Test func aToolIsShownInOnePlace() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        var shown: [String] = []
        vm.showDetachedTab = { shown.append($0) }
        vm.openTool(.history)
        vm.openTool(.insights)
        let tab = WorkspaceTab.tool(.insights).id
        vm.detachTab(tab)
        vm.openTool(.insights)
        #expect(shown == [tab])
        #expect(!vm.groups.contains { $0.tabIDs.contains(tab) })

        vm.closeDetachedTab(tab)
        vm.openTool(.insights)
        #expect(shown == [tab] && vm.activeTabID == tab)
    }

    /// Any tab by its id, and nothing on the screen moves.
    @Test func aTabThatIsNotInSightIsReadByItsID() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.newEditorTab(text: "SELECT 1", title: "First")
        let first = try #require(vm.activeTab?.id)
        vm.openMermaidDiagram(source: "erDiagram\n  a", title: "Second")
        let second = try #require(vm.activeTab?.id)
        let access = TabAccess(keepsOwnText: true)

        let focused = try #require(vm.read(TabRequest(), access))
        #expect(focused.tabID == second && focused.kind == "mermaidDiagram" && focused.query == nil)
        let other = try #require(vm.read(TabRequest(tabID: first), access))
        #expect(other.title == "First" && other.kind == "editor" && other.query?.text == "SELECT 1")
        #expect(vm.read(TabRequest(tabID: "editor:gone"), access) == nil)
        #expect(vm.activeTab?.id == second)
        #expect(Set(vm.tabs.map(\.id)) == [first, second])
    }

    /// What a person called a tab can have a value in it. The name of a table
    /// is one of the schema.
    @Test func theTitleOfATabWithoutItsValues() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:"), title = "Orders of ann@example.com"
        vm.newEditorTab(text: "SELECT 1", title: title)
        #expect(vm.read(TabRequest(), TabAccess())?.title == "(kept back)")
        #expect(vm.read(TabRequest(), TabAccess(keepsOwnText: true))?.title == title)
        vm.openMermaidDiagram(source: "erDiagram\n  a", title: title)
        #expect(vm.read(TabRequest(), TabAccess())?.title == "(kept back)")
        for kind in ["table", "alterTable", "object", "collection", "tool"] { #expect(KeptTitle.of("orders", kind: kind) == "orders") }
        // A chart has the title of its query in its own.
        for kind in ["chart", "a kind of a later version"] { #expect(KeptTitle.of(title, kind: kind) == "(kept back)") }

        let saved = DiagramSubject.saved(UUID(), [], name: title, catalog: nil)
        #expect(!TabFacts.subject(saved, masked).contains("example.com"))
        #expect(TabFacts.subject(saved, everything).contains(title))
    }

    private func controller() throws -> AIPanelController {
        let controller = AIPanelController(
            license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
            backendURL: URL(string: "https://example.invalid")!, store: try BerryStore(path: ":memory:")
        )
        controller.useOfflineAccount()
        controller.licenseStatus = { .trial(daysLeft: 5) }
        controller.bind(session: session(on: RecordedConnection(matching: .contains)), catalog: nil, objects: [], profileID: nil)
        return controller
    }

    /// The same gates as for the other tools: the assistant is on, its texts
    /// are agreed to, the turn still runs, and rows are allowed.
    @Test func theAssistantReadsATabOnlyWhileItMay() async throws {
        let controller = try controller()
        var asked: [Bool] = []
        controller.readTab = { _, access in
            asked.append(access.givesRows)
            return TabAnswer(tabID: "t", kind: "tool", title: "T", pane: nil, facts: "Facts.")
        }
        let executor = try #require(controller.executor)
        let call = AIToolCall(id: "1", name: "read_current_tab", args: [:])
        controller.enabledForConnection = false
        #expect(await executor.execute(call).status == "error")
        #expect(asked.isEmpty)

        controller.giveConsentAndEnable()
        #expect(await executor.execute(call).status == "ok")
        controller.allowSampleRows = true
        #expect(await executor.execute(call).status == "ok")
        #expect(asked == [false, true])
        controller.enabledForConnection = false
        #expect(await executor.execute(call).status == "error")
        #expect(asked.count == 2)
    }
}
