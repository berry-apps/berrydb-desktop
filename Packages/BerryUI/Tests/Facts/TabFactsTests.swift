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
        #expect(kept.contains("Columns: email TEXT") || kept.contains("Columns: email"))
        #expect(kept.contains("It failed: "))
        #expect(!kept.contains("example.com"), "\(kept)")
        #expect(kept.contains("Words such as VALUE_1 and NAME_1 stand for"))
        #expect(text(TabFacts(document, everything)).contains("UPDATE users SET email = 'lee@example.com'"))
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

    // MARK: Diagrams

    @Test func aDiagram() async throws {
        let server = DiagramServer.shop()
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.diagramConnections = DiagramServer.connections()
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
        diagram.board = board
        let selected = TabFacts(diagram, masked)
        #expect(selected.summary.contains("Selected: the table public.customers."))
        #expect(selected.entries.filter { $0.kind == .table }.first?.name == "public.customers")
        // A note is a person's own words.
        #expect(!text(selected).contains("example.com"))
        #expect(text(TabFacts(diagram, everything)).contains("Note about the table public.customers: ask ann@example.com"))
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
            #expect(said.contains(file.lastPathComponent) && !said.contains(file.deletingLastPathComponent().path))
            #expect(said.contains("No table is chosen yet."))
            #expect(!said.contains("example.com"), "\(said)")
        }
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

    @Test func aCollection() {
        let state = CollectionTabState(ref: CollectionRef(name: "people"), kind: .document, connection: GateTestDataSourceConnection())
        state.payloadFilterText = #"{"email": "ann@example.com"}"#
        let reader = TabReader(names: ["people"], language: .script)
        let said = text(TabFacts(state, reader))
        #expect(said.contains("The documents of the collection people."))
        #expect(!said.contains("example.com"), "\(said)")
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
        #expect(shown.selected?.targetSchema == "audit")
        let facts = TabFacts(shown, masked)
        #expect(facts.summary.contains("Findings: 0 critical, 2 warning, 0 info."))
        #expect(facts.entries.first?.text().contains("about the table audit.users") == true)
        #expect(!text(facts).contains("example.com"), "\(text(facts))")
        #expect(text(TabFacts(shown, everything)).contains(example))
    }

    @Test func theGraphExplorer() {
        func key(_ schema: String, _ name: String) -> SchemaObjectKey { SchemaObjectKey(database: schema, name: name, kind: "table") }
        #expect(text(TabFacts(ToolScreens.GraphExplorer(), masked)).contains("Nothing is loaded yet."))
        var shown = ToolScreens.GraphExplorer()
        shown.tables = [key("app", "orders"), key("app", "users"), key("audit", "users")]
        #expect(shown.repeated == ["users"])
        #expect(text(TabFacts(shown, masked)).contains("No table is selected."))
        shown.selected = key("app", "users")
        #expect(text(TabFacts(shown, masked)).contains("What depends on it is still being read."))
        shown.overview = TableGraphOverview(
            table: key("app", "users"), dependsOn: [], dependents: [key("app", "orders")], blastRadius: [key("app", "orders")]
        )
        shown.impact = ImpactSimulator.Report(
            affectedTables: ["users", "orders"],
            affectedQueries: [.init(sql: "SELECT * FROM users WHERE email = 'ann@example.com'", frequency: 3)]
        )
        let facts = TabFacts(shown, masked)
        #expect(facts.entries.first?.text().contains("referred to by 1: app.orders") == true)
        #expect(text(facts).contains("Run 3 times: SELECT * FROM users WHERE email = "))
        #expect(!text(facts).contains("example.com"))
        // The answer for one table is not taken for that of another.
        shown.selected = key("audit", "users")
        #expect(!text(TabFacts(shown, masked)).contains("referred to by"))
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
        let marks = ([2, 1] as [Int64]).map { id in
            SchemaChangeRecord(id: id, profileID: UUID(), at: at, added: 0, changed: 1, removed: 0, relationsAdded: 0, relationsRemoved: 0)
        }
        let shown = ToolScreens.SchemaHistory(marks: .loaded(marks), shown: marks, detail: detail)
        let said = text(TabFacts(shown, masked))
        #expect(said.contains("app.users, changed"))
        #expect(said.contains("changed column email: type from varchar(64) to text; default from none to "))
        #expect(said.contains("Another change, of "))
        #expect(!said.contains("example.com"), "\(said)")
        #expect(text(TabFacts(shown, everything)).contains("'ann@example.com'"))
    }

    @Test func theUsersOfAServer() async {
        let rows = await buffer(["user", "host", "superuser", "can_login", "extra"], [
            [.text("ann"), .text("%"), .bool(false), .bool(true), .text("zq-918273")],
        ])
        #expect(text(TabFacts(users: rows, everything)).contains("User ann, host: \"%\""))
        // A driver can list more than the columns that all of them have.
        #expect(!text(TabFacts(users: rows, everything)).contains("918273"))
        #expect(!text(TabFacts(users: rows, masked)).contains("ann"))
        let accounts = ToolScreens.Accounts(list: [DataSourceUserInfo(username: "ann", roles: ["readWrite"])])
        #expect(text(TabFacts(accounts: accounts, everything)).contains("User ann, roles: readWrite"))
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
        for facts in [TabFacts(history: history, hasMore: true, masked), TabFacts(savedQueries: saved, masked), TabFacts(artifacts: artifacts, masked)] {
            #expect(!text(facts).contains("example.com"), "\(text(facts))")
            #expect(facts.entries.count == 1)
        }
        #expect(text(TabFacts(history: history, hasMore: true, masked)).contains("and there are older ones"))
        #expect(text(TabFacts(savedQueries: saved, everything)).contains(sql))
        let backup = BackupFile(url: URL(fileURLWithPath: "/Users/ann/backups/shop.sql"), modified: Date(), isBundle: false)
        #expect(text(TabFacts(backups: [backup])).contains("Backup \"shop.sql\""))
        #expect(!text(TabFacts(backups: [backup])).contains("/Users/ann"))
    }

    // MARK: Every tab of a window

    @Test func everyToolSaysWhatItIsBeforeAnythingIsLoaded() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        for kind in WorkspaceToolKind.allCases {
            let facts = vm.facts(of: .tool(kind), masked)
            #expect(facts.summary.first?.isEmpty == false, "\(kind)")
        }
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
