import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Explain in an editor tab on SQLite: a tab of its own with what the plan
/// says in words.
@MainActor
@Suite("Plans in an editor tab")
struct EditorPlanTests {
    private func sqlite(on connection: any DriverConnection, driver: DriverID = .sqlite, isReadOnly: Bool = false) -> Session {
        let dialect: any SQLDialect = switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        default: SQLiteDialect()
        }
        return Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "shop", isReadOnly: isReadOnly),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: dialect, driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
    }

    private func answering(_ rows: [[BerryValue]], columns: [String] = ["id", "parent", "notused", "detail"]) -> RecordedConnection {
        RecordedConnection(matching: .contains, replies: [.rows("EXPLAIN", columns: columns, rows: rows)])
    }

    private func finish(_ document: EditorDocument) async throws -> EditorResult {
        try await until { await !document.isRunning }
        return try #require(document.results.last)
    }

    private let objects = [SchemaObject(kind: .table, name: "customers")]
    private let everyCustomer = PlanSummary.Finding.readsEveryRow(of: "customers")

    @Test(arguments: [DriverID.sqlite, .libsql])
    func explainGivesAPlanWithItsSummary(driver: DriverID) async throws {
        let connection = answering([[.int(2), .int(0), .int(0), .text("SCAN c")]])
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM customers c")
        document.pane = ResultPaneState(selected: .message, isCollapsed: true, showsPlanGrid: true)

        document.explain(on: sqlite(on: connection, driver: driver), objects: objects)
        let result = try await finish(document)

        guard case .plan(let summary, let outline) = result.plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(summary.finding == everyCustomer)
        #expect(outline.items.map { $0.spokenText(basis: .cost) } == ["Reads every row, customers, SCAN c"])
        #expect(result.plan?.statement == "SELECT * FROM customers c")
        // The rows of the server stay for Original.
        #expect(result.buffer.rows.count == 1)
        #expect(document.hasOnlyPlans)
        // The plan is in sight, whatever was open before.
        #expect(document.shownTab == .result(result.id))
        #expect(!document.pane.isCollapsed && !document.pane.showsPlanGrid)
        #expect(result.plan?.missingRowLimit == QueryService.defaultAutoLimit)
    }

    @Test func aWriteAndAStatementWithLimitMissNoRowLimit() async throws {
        for sql in ["DELETE FROM customers WHERE id = 1", "SELECT * FROM customers LIMIT 5"] {
            let document = EditorDocument(title: "Plan", text: sql)
            document.explain(on: sqlite(on: answering([])))
            let plan = try #require(try await finish(document).plan)
            #expect(plan.missingRowLimit == nil)
        }
    }

    /// With `isConnectedSo` false the mode was turned on after it connected.
    private func readOnlyMySQL(on connection: any DriverConnection, isConnectedSo: Bool = true) -> Session {
        let session = sqlite(on: connection, driver: .mysql, isReadOnly: isConnectedSo)
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        return session
    }

    /// MySQL and MariaDB plan no write in read-only mode. The plan that is
    /// shown says that it is of a query, wherever it is shown or copied.
    @Test func aWriteOnAReadOnlyConnectionShowsThePlanOfItsQuery() async throws {
        let document = try PlanPicture.document("scan-filter", in: "mysql84")
        let connection = answering([[.text(document)]], columns: ["EXPLAIN"])
        let editor = EditorDocument(title: "Plan", text: "UPDATE orders SET note = 'x' WHERE product_id = 7")
        editor.explain(on: readOnlyMySQL(on: connection), objects: [SchemaObject(kind: .table, name: "orders")])
        let result = try await finish(editor)

        let read = "SELECT * FROM orders WHERE product_id = 7"
        #expect(connection.statements.filter { $0.contains("orders") } == ["EXPLAIN FORMAT=JSON \(read)"])
        let plan = try #require(result.plan)
        #expect(plan.standsForWrite && plan.statement == read && plan.kept?.statement == read)
        #expect(plan.kept?.standsForWrite == true)
        #expect(plan.missingRowLimit == nil && !plan.canBeMeasured)
        #expect(plan.differencesFromRun == [L("Plan of the SELECT only")])
        #expect(plan.substituteNotice?.title == L("This is the plan of the SELECT that finds the rows."))
        guard case .plan(let summary, let outline) = plan.reading else {
            Issue.record("not read")
            return
        }
        let copied = plan.markdown(summary, outline)
        #expect(copied.contains(L("Plan of the SELECT only")))
        #expect(try copied.contains(#require(plan.substituteNotice?.detail)))
    }

    @Test func aWriteThatFindsNoRowsSaysWhyThereIsNoPlan() async throws {
        let connection = answering([])
        let editor = EditorDocument(title: "Plan", text: "INSERT INTO orders VALUES (1)")
        editor.explain(on: readOnlyMySQL(on: connection))
        let result = try await finish(editor)
        #expect(connection.statements.isEmpty)
        #expect(result.plan?.standsForWrite == false)
        #expect(result.failure?.message == PlanRequestRefused.onlyWrites.localizedDescription)
    }

    /// The server would let a function that the query calls write there.
    @Test func aWriteIsNotPlannedBeforeTheReconnect() async throws {
        let connection = answering([])
        let editor = EditorDocument(title: "Plan", text: "DELETE FROM orders WHERE product_id = 7")
        editor.explain(on: readOnlyMySQL(on: connection, isConnectedSo: false))
        let result = try await finish(editor)
        #expect(!connection.statements.contains { $0.contains("orders") })
        #expect(result.failure?.message == PlanRequestRefused.needsReconnect.localizedDescription)
        let plan = try #require(result.plan)
        #expect(plan.standsForWrite && plan.substituteNotice == nil)
    }

    /// Saved only on request (`ViewSnapshot`).
    @Test func pictureOfAPlanInPlaceOfAWrite() async throws {
        for language in ["en", "vi"] {
            let notice = MeasurementNotice(plannedByQuery: "MySQL", bundle: try PlanPicture.bundle(language))
            for width in [900.0, 420] {
                try await ViewSnapshot.write(
                    "plan-of-select-\(language)-\(Int(width))", size: NSSize(width: width, height: 110),
                    MeasurementWarning(notice: notice, symbol: "info.circle", color: .secondary)
                )
            }
        }
    }

    @Test func aPlanWithoutStepsIsStillAPlan() async throws {
        let document = EditorDocument(title: "Plan", text: "DELETE FROM customers")
        document.explain(on: sqlite(on: answering([])))
        guard case .noSteps = try await finish(document).plan?.reading else {
            Issue.record("not told")
            return
        }
        #expect(document.hasOnlyPlans)
    }

    @Test func aPlanThatCannotBeReadKeepsTheRows() async throws {
        let document = EditorDocument(title: "Plan", text: "SELECT 1")
        document.explain(on: sqlite(on: answering([[.int(2), .int(9), .int(0), .text("SCAN c")]])))
        let result = try await finish(document)
        guard case .unreadable = result.plan?.reading else {
            Issue.record("read all the same")
            return
        }
        #expect(result.buffer.rows == [[.int(2), .int(9), .int(0), .text("SCAN c")]])
    }

    /// SQLite has no numbers and no file format for a plan.
    @Test func aPlanOfSQLiteIsCopiedAndSavedWithItsRows() async throws {
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM customers c")
        document.explain(on: sqlite(on: answering([[.int(2), .int(0), .int(0), .text("SCAN c")]])), objects: objects)
        let result = try await finish(document)
        guard let plan = result.plan, case .plan(let summary, let outline) = plan.reading else {
            Issue.record("not read")
            return
        }
        #expect(plan.markdown(summary, outline) == """
            Reads every row of customers.

            Estimated, not run · SQLite · Run returns at most \(QueryService.defaultAutoLimit.formatted()) rows

            | What it does | On | SQLite step |
            |---|---|---|
            | Reads every row | customers | SCAN c |

            """)
        #expect(result.buffer.originalPlan.fileExtension == "csv")
        #expect(result.buffer.originalPlan.text.split(whereSeparator: \.isNewline) == ["id,parent,notused,detail", "2,0,0,SCAN c"])
    }

    /// A step can start with the name of a table or a value, and a spreadsheet
    /// would run some of them. Numbers stay numbers.
    @Test func aPlanSavedAsCSVHoldsNoFormulas() async throws {
        let details = ["=1+1", "+1", "-a", "@a", "SCAN c"]
        let rows: [[BerryValue]] = details.map { [.int(-2), .double(-0.5), .int(0), .text($0)] }
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM customers c")
        document.explain(on: sqlite(on: answering(rows)), objects: objects)
        let saved = try await finish(document).buffer.originalPlan
        #expect(saved.fileExtension == "csv")
        #expect(saved.text.split(whereSeparator: \.isNewline).dropFirst() == [
            "-2,-0.5,0,\"'=1+1\"", "-2,-0.5,0,\"'+1\"", "-2,-0.5,0,\"'-a\"", "-2,-0.5,0,\"'@a\"", "-2,-0.5,0,SCAN c",
        ])
    }

    /// In both ways the menu runs a text, with and without Auto-commit.
    @Test(arguments: [true, false])
    func anExplainRunFromTheMenuKnowsTheTables(autoCommit: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(fixture.profile("plans"))
            let document = try fixture.newEditor(typing: "EXPLAIN QUERY PLAN SELECT * FROM t x")
            fixture.workspace.transaction.autoCommit = autoCommit
            fixture.workspace.runFocusedEditor()
            try await until { await document.results.last?.plan?.reading != nil }
            guard case .plan(let summary, _) = document.results.last?.plan?.reading else {
                Issue.record("not read")
                return
            }
            #expect(summary.finding == .readsEveryRow(of: "t"))
            #expect(summary.unmatched == [])
        }
    }

    @Test func readingEndsWithTheTaskThatWaitsForIt() async {
        let rows: [[BerryValue]] = (1...5_000).map { [.int($0), .int(0), .int(0), .text("SCAN customers")] }
        let columns = ["id", "parent", "notused", "detail"].map { ColumnMeta(name: $0, declaredType: "") }
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PlanResult.read(
                RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows), statement: "SELECT * FROM customers",
                objects: [], driver: .sqlite
            )
        }
        guard case .stopped = await work.value else {
            Issue.record("read to the end")
            return
        }
    }

    /// On an engine whose plans are read and on one whose plans are rows.
    @Test(arguments: [DriverID.sqlite, .mongodb])
    func aPlanThatFailedHasTheErrorTabAlone(driver: DriverID) async throws {
        let failing = RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN")])
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM t")
        document.pane = ResultPaneState(selected: .summary, isCollapsed: true)
        document.explain(on: sqlite(on: failing, driver: driver))
        let failed = try await finish(document)
        #expect((failed.plan != nil) == (driver == .sqlite))
        #expect(failed.plan?.reading == nil)
        #expect(failed.failure != nil)
        #expect(document.shownTab == .error(failed.id))
        #expect(document.resultSets.isEmpty)
        #expect(!document.pane.isCollapsed)
    }

    @Test func aStoppedPlanIsStillAPlan() async throws {
        let stuck = HeldStatement("EXPLAIN")
        let document = EditorDocument(title: "Plan", text: "SELECT 1")
        document.explain(on: sqlite(on: RecordedConnection(matching: .contains, hold: stuck.hold)))
        try await until { await !document.results.isEmpty }
        #expect(document.results.first?.plan != nil)
        document.cancel()
        stuck.release()
        let result = try await finish(document)
        #expect(result.buffer.state == .cancelled)
        #expect(result.plan?.reading == nil)
    }

    private struct ApprovingPrompter: WritePrompter {
        var whileAsking: @MainActor @Sendable () -> Void = {}

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            await whileAsking()
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    /// The server has answered already, so there is no statement to stop, and
    /// the one after it is a write.
    @Test(arguments: [true, false])
    func nothingRunsAfterAStopWhileAPlanIsRead(byClosingTheTab: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let reading = HeldStatement("sqlite_temp_master")
            let connection = RecordedConnection(
                matching: .contains,
                replies: [.rows("EXPLAIN", columns: ["id", "parent", "notused", "detail"], rows: [[.int(2), .int(0), .int(0), .text("SCAN t")]])],
                hold: reading.hold
            )
            let session = sqlite(on: connection)
            fixture.workspace.session = session
            let document = try fixture.newEditor(typing: "EXPLAIN QUERY PLAN SELECT * FROM t; DELETE FROM t WHERE id = 1")
            document.run(.all, on: session, presenter: ApprovingPrompter())
            try await until { connection.statements.contains { $0.contains("sqlite_temp_master") } }
            #expect(document.results.first?.buffer.state == .complete)

            if byClosingTheTab {
                fixture.workspace.closeTab(id: try #require(fixture.workspace.activeTabID))
            } else {
                document.cancel()
            }
            try await until { await !document.isRunning }
            #expect(!connection.statements.contains { $0.contains("DELETE") })
            fixture.workspace.session = nil
        }
    }

    /// The first statement has just ended and the second has not begun.
    @Test func nothingRunsAfterAStopBetweenTwoStatements() async throws {
        let first = HeldStatement("SELECT")
        let connection = RecordedConnection(matching: .contains, hold: first.hold)
        let document = EditorDocument(title: "Two", text: "SELECT 1; DELETE FROM t WHERE id = 1")
        document.run(.all, on: sqlite(on: connection), presenter: ApprovingPrompter())
        try await until { await !document.results.isEmpty }
        let buffer = try #require(document.results.first?.buffer)
        withObservationTracking { _ = buffer.state } onChange: {
            Task(priority: .high) { @MainActor in document.cancel() }
        }
        first.release()
        try await until { await !document.isRunning }
        #expect(buffer.state == .complete)
        #expect(!connection.statements.contains { $0.contains("DELETE") })

        // The next run is not a stopped one.
        document.run(.all, on: sqlite(on: connection), presenter: ApprovingPrompter())
        try await until { await !document.isRunning }
        #expect(connection.statements.contains { $0.contains("DELETE") })
    }

    /// The tab can be closed while the approval is asked for.
    @Test(arguments: [true, false])
    func nothingRunsAfterAStopBeforeTheFirstStatement(inATransaction: Bool) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = sqlite(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let document = EditorDocument(title: "Write", text: "DELETE FROM t")
        let presenter = ApprovingPrompter { document.cancel() }
        if inATransaction {
            let transaction = TransactionController()
            transaction.autoCommit = false
            await document.run(.all, on: session, within: transaction, presenter: presenter)
        } else {
            document.run(.all, on: session, presenter: presenter)
        }
        try await until { await !document.isRunning }
        #expect(connection.statements == [])
    }

    /// The server has no plan in the document for most writes.
    @Test func mysqlAnswersWithADocumentOrATable() async throws {
        let scan = #"{"query_block": {"table": {"table_name": "customers", "access_type": "ALL", "rows_examined_per_scan": 40}}}"#
        let empty = #"{"query_plan": {"operation": "<not executable by iterator executor>"}, "query_type": "update"}"#
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN FORMAT=JSON SELECT", columns: ["EXPLAIN"], rows: [[.text(scan)]]),
            .rows("EXPLAIN FORMAT=JSON UPDATE", columns: ["EXPLAIN"], rows: [[.text(empty)]]),
            .rows(
                "EXPLAIN FORMAT=TRADITIONAL UPDATE", columns: ["id", "select_type", "table", "type", "key", "rows"],
                rows: [[.int(1), .text("UPDATE"), .text("customers"), .text("range"), .text("PRIMARY"), .int(1)]]
            ),
        ])
        let found = PlanSummary.Finding.findsRows(.init(names: ["customers"], index: .primaryKey, range: nil))
        for (sql, finding) in [
            ("SELECT * FROM customers", everyCustomer), ("UPDATE customers SET city = 'Marsh Hill' WHERE id < 3", found),
        ] {
            let document = EditorDocument(title: "Plan", text: sql)
            document.explain(on: sqlite(on: connection, driver: .mysql), objects: objects)
            guard case .plan(let summary, _) = try await finish(document).plan?.reading else {
                Issue.record("not read: \(sql)")
                continue
            }
            #expect(summary.finding == finding)
        }
    }

    @Test func otherEnginesKeepTheirRows() async throws {
        let connection = answering([[.text("Seq Scan on customers")]], columns: ["QUERY PLAN"])
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM customers")
        document.pane.selected = .summary
        document.explain(on: sqlite(on: connection, driver: .mongodb), objects: objects)
        let result = try await finish(document)
        #expect(result.plan == nil)
        #expect(result.buffer.rows == [[.text("Seq Scan on customers")]])
        #expect(document.shownTab == .summary)
        #expect(!document.hasOnlyPlans)
    }

    @Test func aTypedExplainIsReadAndTheRunIsStillReported() async throws {
        let connection = answering([[.int(2), .int(0), .int(0), .text("SCAN c")]])
        let document = EditorDocument(title: "Typed", text: "EXPLAIN QUERY PLAN SELECT * FROM customers c")
        document.pane.selected = .summary
        document.run(.all, on: sqlite(on: connection), objects: objects, presenter: nil)
        let result = try await finish(document)
        guard case .plan(let summary, _) = result.plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(summary.finding == everyCustomer)
        #expect(!document.hasOnlyPlans)
        #expect(document.shownTab == .summary)

        document.text = "SELECT 1"
        document.run(.all, on: sqlite(on: answering([])), presenter: nil)
        #expect(try await finish(document).plan == nil)
    }

    /// The sample database through the driver, as a new user meets it.
    @Test func theSampleDatabase() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sample.sqlite")
        try SampleDatabase.ensureFile(at: file, script: SampleDatabase.script())
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: file.path))
        let objects = try await SchemaCatalog(session: session).objects()

        func summary(_ sql: String) async throws -> PlanSummary? {
            let document = EditorDocument(title: "Plan", text: sql)
            document.explain(on: session, objects: objects)
            guard case .plan(let summary, _) = try await finish(document).plan?.reading else { return nil }
            return summary
        }

        let scan = try await summary("SELECT name FROM customers WHERE city = 'Oakmont'")
        #expect(scan?.finding == everyCustomer)
        #expect(scan?.advice == .init(table: "customers", column: "city"))
        // The names in this plan are the aliases inside the view.
        #expect(try await summary("SELECT * FROM product_revenue")?.unmatched == [])
        for try await _ in session.connection.execute("CREATE INDEX customers_city ON customers (city)") {}
        #expect(try await summary("SELECT name FROM customers WHERE city = 'Oakmont'")?.finding
            == .findsRows(.init(names: ["customers"], index: .named("customers_city", coversTheRead: false), range: nil)))

        let join = """
            SELECT c.name, p.name FROM orders o JOIN customers c ON c.id = o.customer_id
            JOIN order_items i ON i.order_id = o.id JOIN products p ON p.id = i.product_id
            """
        let document = EditorDocument(title: "Plan", text: join)
        document.explain(on: session, objects: objects)
        guard case .plan(_, let outline) = try await finish(document).plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(Set(outline.roots.map(\.text.target)).isSuperset(of: ["orders", "customers", "order_items", "products"]))
        #expect(outline.items.allSatisfy { !$0.text.action.isEmpty })
        await manager.close(session.id)
    }
}

/// What a plan tab looks like in every state. The pictures are saved only on
/// request (`ViewSnapshot`).
@MainActor
@Suite("Plan tab pictures", .serialized)
struct PlanResultViewTests {
    private static let objects = ["customers", "orders", "order_items", "products"].map { SchemaObject(kind: .table, name: $0) }

    private static let tables: [String: PlanSchema.Table] = [
        "customers": .init(columns: ["id", "name", "city"], indexedFirst: ["id"]),
        "orders": .init(columns: ["id", "customer_id", "ordered_at", "status", "total", "city"], indexedFirst: ["id", "customer_id"]),
    ]

    private func plan(_ statement: String, age: TimeInterval = 0, missingRowLimit: Int? = 1_000) -> PlanResult {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlite, name: "BerryDB Sample"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true),
            dialect: SQLiteDialect(), driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
        return PlanResult(
            statement: statement, session: session, missingRowLimit: missingRowLimit,
            requestedAt: Date(timeIntervalSinceNow: -age)
        )
    }

    /// The view for the answer `details`, each with the level it stands at.
    private func view(_ statement: String, _ details: [(Int, String)], original: Bool = false) async -> PlanResultView {
        var open: [Int64] = [], rows: [[BerryValue]] = []
        for (index, (depth, detail)) in details.enumerated() {
            open = Array(open.prefix(depth))
            rows.append([.int(Int64(index + 2)), .int(open.last ?? 0), .int(0), .text(detail)])
            open.append(Int64(index + 2))
        }
        return await view(statement, rows: rows, original: original)
    }

    private func view(_ statement: String, rows: [[BerryValue]], original: Bool = false) async -> PlanResultView {
        let columns = ["id", "parent", "notused", "detail"].map { ColumnMeta(name: $0, declaredType: "") }
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows(rows))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        var plan = plan(statement)
        plan.reading = await PlanResult.read(
            RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows), statement: statement,
            objects: Self.objects, schema: PlanSchema(tables: Self.tables), driver: .sqlite
        )
        return PlanResultView(plan: plan, buffer: buffer, showsOriginal: original)
    }

    private let size = NSSize(width: 700, height: 260)

    @Test func readPlans() async throws {
        try await ViewSnapshot.write("plan-sqlite-full-read", size: size, view(
            "SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.ordered_at > '2026-01-01' ORDER BY c.name",
            [(0, "SCAN o"), (0, "SEARCH c USING INTEGER PRIMARY KEY (rowid=?)"), (0, "USE TEMP B-TREE FOR ORDER BY")]
        ))
        try await ViewSnapshot.write("plan-sqlite-index-search", size: size, view(
            "SELECT * FROM customers WHERE city = 'Oakmont'", [(0, "SEARCH customers USING INDEX customers_city (city=?)")]
        ))
        try await ViewSnapshot.write("plan-sqlite-temporary-index", size: size, view(
            "SELECT * FROM orders o JOIN customers c ON c.city = o.status",
            [(0, "SCAN o"), (0, "BLOOM FILTER ON c (city=?)"), (0, "SEARCH c USING AUTOMATIC COVERING INDEX (city=?)")]
        ))
        try await ViewSnapshot.write("plan-sqlite-view", size: size, view(
            "SELECT * FROM late_orders", [(0, "SCAN o"), (0, "SEARCH zz USING INTEGER PRIMARY KEY (rowid=?)")]
        ))
        try await ViewSnapshot.write("plan-sqlite-read-again", size: size, view(
            "SELECT c.name, (SELECT sum(o.total) FROM orders o WHERE o.city = c.city) FROM customers c",
            [(0, "SCAN c"), (0, "CORRELATED SCALAR SUBQUERY 1"), (1, "SCAN o")]
        ))
        try await ViewSnapshot.write("plan-sqlite-one-table", size: size, view(
            "SELECT * FROM customers WHERE city = 'Oakmont' ORDER BY name",
            [(0, "SCAN customers"), (0, "USE TEMP B-TREE FOR ORDER BY")]
        ))
        try await ViewSnapshot.write("plan-original", size: size, view(
            "SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.status = 'late'", [
                (0, "SEARCH o USING INDEX orders_status_ordered_at (status=? AND ordered_at>? AND ordered_at<?)"),
                (0, "SEARCH c USING INTEGER PRIMARY KEY (rowid=?)"),
            ], original: true
        ))
        try await ViewSnapshot.write("plan-sqlite-range", size: size, view(
            "SELECT * FROM orders WHERE status = 'late' AND ordered_at > '2026-01-01'",
            [(0, "SEARCH orders USING INDEX orders_status_ordered_at (status=? AND ordered_at>?)")]
        ))
        try await ViewSnapshot.write("plan-sqlite-table", size: NSSize(width: 700, height: 420), view(
            """
            SELECT c.name, l.total FROM customers c JOIN (SELECT customer_id, sum(total) total FROM orders GROUP BY 1) l
            ON l.customer_id = c.id WHERE c.id IN (SELECT customer_id FROM orders WHERE status = 'late') ORDER BY 2
            """,
            [
                (0, "MATERIALIZE l"), (1, "SCAN orders USING INDEX orders_customer_id"), (0, "SCAN l"),
                (0, "SEARCH c USING INTEGER PRIMARY KEY (rowid=?)"), (0, "LIST SUBQUERY 2"),
                (1, "SEARCH orders USING INDEX orders_status (status=?)"), (1, "CREATE BLOOM FILTER"),
                (0, "USE TEMP B-TREE FOR ORDER BY"),
            ]
        ))
        let many = (0..<1_000).map { index in
            index % 10 == 0 ? (0, "MATERIALIZE part\(index / 10)") : (1, "SCAN orders")
        }
        try await ViewSnapshot.write("plan-1000-steps", size: NSSize(width: 700, height: 420), view("SELECT 1 FROM orders", many))
    }

    /// The whole tab, where the plan has its own name and none of the actions
    /// of a data grid.
    @Test func theEditorTab() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.rows(
            "EXPLAIN", columns: ["id", "parent", "notused", "detail"],
            rows: [[.int(2), .int(0), .int(0), .text("SCAN customers")]]
        )])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlite, name: "BerryDB Sample"), connection: connection,
            capabilities: Capabilities(explain: true), dialect: SQLiteDialect(), driverDisplayName: "SQLite",
            tunnel: nil, recordHistory: false
        )
        let document = EditorDocument(title: "Plan", text: "SELECT name FROM customers WHERE city = 'Oakmont'")
        document.explain(on: session, objects: Self.objects)
        try await until { await !document.isRunning }
        try await ViewSnapshot.write(
            "plan-editor-tab", size: NSSize(width: 700, height: 520),
            EditorTabView(document: document, session: session, objects: Self.objects, confirmReread: { $0() })
        )
    }

    @Test func otherStates() async throws {
        try await ViewSnapshot.write("plan-unreadable", size: size, view(
            "SELECT * FROM customers", rows: [[.int(2), .int(7), .int(0), .text("SCAN customers")]]
        ))
        try await ViewSnapshot.write("plan-no-steps", size: size, view("DELETE FROM customers", rows: []))
        let many = (1...(PlanReader.stepLimit + 1)).map { [BerryValue.int(Int64($0)), .int(0), .int(0), .text("SCAN customers")] }
        try await ViewSnapshot.write("plan-too-large", size: size, view("SELECT * FROM customers", rows: many))

        let waiting = ResultBuffer()
        try await ViewSnapshot.write("plan-waiting", size: size, PlanResultView(
            plan: plan("SELECT * FROM customers", age: 12), buffer: waiting, showsOriginal: false
        ))
        let failed = ResultBuffer()
        failed.consume(AsyncThrowingStream { $0.finish(throwing: DriverError.queryFailed(message: "no such table: custmers", code: nil)) })
        await failed.waitUntilFinished()
        try await ViewSnapshot.write("plan-error", size: size, PlanResultView(
            plan: plan("SELECT * FROM custmers"), buffer: failed, showsOriginal: false
        ))
    }
}
