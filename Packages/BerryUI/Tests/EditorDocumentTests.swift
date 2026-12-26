@testable import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// `EditorDocument.loadSnapshotResults`: reopening
/// an artifact with a captured result snapshot shows "what did the agent
/// actually get back" through the same result grid a live run would.
@MainActor
@Suite("EditorDocument result snapshots")
struct EditorDocumentTests {
    @Test func loadSnapshotResultsPopulatesOneResultPerStatement() async throws {
        let document = EditorDocument(title: "Reopened", text: "SELECT 1; SELECT 2")

        document.loadSnapshotResults([
            (sql: "SELECT 1", columns: ["a", "b"], rows: [["1", "2"], [nil, "x"]]),
            (sql: "SELECT 2", columns: ["c"], rows: [["y"]]),
        ])
        for result in document.results { await result.buffer.waitUntilFinished() }

        #expect(document.results.count == 2)
        #expect(document.results[0].sql == "SELECT 1")
        #expect(document.results[0].buffer.columns.map(\.name) == ["a", "b"])
        #expect(document.results[0].buffer.rows == [[.text("1"), .text("2")], [.null, .text("x")]])
        #expect(document.results[1].sql == "SELECT 2")
        #expect(document.results[1].buffer.columns.map(\.name) == ["c"])
        #expect(document.results[1].buffer.rows == [[.text("y")]])
    }

    @Test func loadSnapshotResultsIsANoOpForAnEmptyList() {
        let document = EditorDocument(title: "Untouched", text: "SELECT 1")

        document.loadSnapshotResults([])

        #expect(document.results.isEmpty)
    }

    @Test func tableDetailsCacheKeyedByTableRefSeparatesCrossSchemaTables() {
        let document = EditorDocument(title: "Multi-schema test", text: "")
        let refA = TableRef(database: "schema_a", name: "items")
        let refB = TableRef(database: "schema_b", name: "items")
        let detailA = TableDetail(
            ref: refA,
            columns: [ColumnInfo(name: "price", declaredType: "numeric", isNullable: false, defaultValue: nil, isPrimaryKey: false)],
            indexes: [],
            foreignKeys: []
        )
        let detailB = TableDetail(
            ref: refB,
            columns: [ColumnInfo(name: "sku", declaredType: "text", isNullable: false, defaultValue: nil, isPrimaryKey: false)],
            indexes: [],
            foreignKeys: []
        )

        document.tableDetails[refA] = detailA
        document.tableDetails[refB] = detailB

        #expect(document.tableDetails[refA]?.columns.map(\.name) == ["price"])
        #expect(document.tableDetails[refB]?.columns.map(\.name) == ["sku"])
    }

    @Test func editorCompletionIsolatesMultiSchemaColumnsAndQuotesComponents() {
        let objects = [
            SchemaObject(kind: .table, name: "items", database: "schema_a"),
            SchemaObject(kind: .table, name: "items", database: "schema_b")
        ]
        let refA = TableRef(database: "schema_a", name: "items")
        let refB = TableRef(database: "schema_b", name: "items")
        let detailA = TableDetail(
            ref: refA,
            columns: [ColumnInfo(name: "price", declaredType: "numeric", isNullable: false, defaultValue: nil, isPrimaryKey: false)],
            indexes: [],
            foreignKeys: []
        )
        let detailB = TableDetail(
            ref: refB,
            columns: [ColumnInfo(name: "sku", declaredType: "text", isNullable: false, defaultValue: nil, isPrimaryKey: false)],
            indexes: [],
            foreignKeys: []
        )

        let document = EditorDocument(title: "Query", text: "")
        document.tableDetails[refA] = detailA
        document.tableDetails[refB] = detailB

        let dialect = TestSQLDialect()

        // 1. Alias in schema_a: only price, never sku
        let scriptA = "SELECT * FROM schema_a.items i WHERE i."
        let suggestionsA = CompletionProvider.suggestions(
            script: scriptA,
            utf16Cursor: scriptA.utf16.count,
            objects: objects,
            tableDetails: document.tableDetails
        )
        let itemsA = suggestionsA.map {
            CompletionItem(
                display: $0.text,
                insert: $0.insertText(dialect: dialect),
                icon: $0.iconName,
                detail: $0.detail
            )
        }
        #expect(itemsA.contains { $0.display == "price" && $0.detail == "schema_a.items" && $0.insert == "price" })
        #expect(!itemsA.contains { $0.display == "sku" })

        // 2. Alias in schema_b: only sku, never price
        let scriptB = "SELECT * FROM schema_b.items i WHERE i."
        let suggestionsB = CompletionProvider.suggestions(
            script: scriptB,
            utf16Cursor: scriptB.utf16.count,
            objects: objects,
            tableDetails: document.tableDetails
        )
        let itemsB = suggestionsB.map {
            CompletionItem(
                display: $0.text,
                insert: $0.insertText(dialect: dialect),
                icon: $0.iconName,
                detail: $0.detail
            )
        }
        #expect(itemsB.contains { $0.display == "sku" && $0.detail == "schema_b.items" && $0.insert == "sku" })
        #expect(!itemsB.contains { $0.display == "price" })

        // 3. Reversed objects order: schema_a still resolves only price
        let reversedObjects = Array(objects.reversed())
        let suggestionsAReversed = CompletionProvider.suggestions(
            script: scriptA,
            utf16Cursor: scriptA.utf16.count,
            objects: reversedObjects,
            tableDetails: document.tableDetails
        )
        #expect(suggestionsAReversed.contains { $0.text == "price" })
        #expect(!suggestionsAReversed.contains { $0.text == "sku" })

        // 4. Table suggestion insertion: qualified and component-quoted
        let scriptTable = "SELECT * FROM "
        let tableSuggestions = CompletionProvider.suggestions(
            script: scriptTable,
            utf16Cursor: scriptTable.utf16.count,
            objects: objects,
            tableDetails: document.tableDetails
        )
        let tableItems = tableSuggestions.map {
            CompletionItem(
                display: $0.text,
                insert: $0.insertText(dialect: dialect),
                icon: $0.iconName,
                detail: $0.detail
            )
        }
        let itemB = tableItems.first { $0.detail == "schema_b" }
        #expect(itemB != nil)
        #expect(itemB?.display == "items")
        #expect(itemB?.insert == "\"schema_b\".\"items\"")
    }
}

/// A run of the editor on production asks once for the whole run, and the
/// statements it approved then run without asking again. The test passes
/// its prompter to the run rather than installing it process-wide, where
/// suites running at the same time would answer each other's prompts.
@MainActor
@Suite("EditorDocument explain")
struct EditorDocumentExplainTests {
    /// The plan of the statement at the cursor, asked for inside the user's
    /// transaction. On PostgreSQL a refused EXPLAIN would otherwise leave
    /// every later statement of it refused as well.
    @Test(arguments: [true, false])
    func explainInsideOpenTransactionUsesSavepoint(succeeds: Bool) async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: succeeds ? [.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.text("Result")]])]
                : [.fails("EXPLAIN")]
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .postgres, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: PostgresDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController(session: session)
        #expect(await controller.begin(session: session))
        let document = EditorDocument(title: "Plan", text: "SELECT 1")

        document.explain(on: session)
        while document.isRunning { try await Task.sleep(for: .milliseconds(5)) }

        let explain = "EXPLAIN (VERBOSE, FORMAT JSON) SELECT 1"
        let undo = succeeds ? [] : ["ROLLBACK TO SAVEPOINT berrydb_apply_1"]
        #expect(connection.statements
            == ["BEGIN", "SAVEPOINT berrydb_apply_1", explain] + undo + ["RELEASE SAVEPOINT berrydb_apply_1"])
        let buffer = try #require(document.results.first?.buffer)
        if succeeds {
            #expect(buffer.state == .complete)
            #expect(buffer.rows == [[.text("Result")]])
        } else {
            guard case .failed(let message) = buffer.state else {
                Issue.record("The refused plan ended as \(buffer.state)")
                return
            }
            #expect(message.contains("permission denied"))
        }
        #expect(controller.isActive)
    }
}

/// Explain on a connection apart from the session's own.
@MainActor
@Suite("EditorDocument explain on another connection")
struct EditorDocumentSidePlanTests {
    /// Another tab's statement keeps the session's connection busy. The plan
    /// arrives all the same, and stopping one ends that plan alone.
    @Test func explainAndItsStopLeaveTheSessionsConnectionAlone() async throws {
        let long = HeldStatement("long"), stuck = HeldStatement("stuck")
        let main = RecordedConnection(matching: .contains, hold: long.hold)
        let side = RecordedConnection(
            matching: .contains, replies: [.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.text("Result")]])],
            hold: stuck.hold
        )
        let plans = SplitPlans(main: main, side: side)
        defer { SessionStateTracker.shared.forget(sessionID: plans.session.id) }
        let other = EditorDocument(title: "Other", text: "SELECT long")
        other.run(.all, on: plans.session, presenter: nil)
        try await until { main.statements.contains { $0.contains("long") } }
        let sent = main.statements

        let document = EditorDocument(title: "Plan", text: "SELECT 1")
        document.explain(on: plans.session, through: plans.router, presenter: nil)
        try await until { await !document.isRunning }
        #expect(document.results.first?.buffer.rows == [[.text("Result")]])

        document.text = "SELECT stuck"
        document.explain(on: plans.session, through: plans.router, presenter: nil)
        try await until { side.statements.contains("EXPLAIN (VERBOSE, FORMAT JSON) SELECT stuck") }
        document.stop()
        try await until { await !document.isRunning }

        #expect(document.results.first?.buffer.state == .cancelled)
        #expect(main.cancelRequests == 0)
        #expect(main.statements == sent)
        #expect(other.isRunning)
        long.release()
        try await until { await !other.isRunning }
        await plans.router.closeAll()
    }
}

/// Explain on SQL Server, whose plan is one cell of XML.
@MainActor
@Suite("EditorDocument explain on SQL Server")
struct EditorDocumentShowplanTests {
    private func session(on connection: SwitchedPlanConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: .sqlserver, name: "recorded"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    private func explain(_ sql: String, on session: Session) async throws -> EditorResult {
        let document = EditorDocument(title: "Plan", text: sql)
        document.explain(on: session, presenter: nil)
        while document.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(document.results.count == 1)
        return try #require(document.results.first)
    }

    /// The result names the statement, which was not run, so nothing that
    /// would run it again or edit its table is offered.
    @Test func explainShowsRawPlanAsFinishedResult() async throws {
        let connection = SwitchedPlanConnection()
        let session = session(on: connection)

        let result = try await explain("SELECT * FROM orders", on: session)

        #expect(connection.batches == ["SET SHOWPLAN_XML ON", "SELECT * FROM orders", "SET SHOWPLAN_XML OFF"])
        #expect(result.origin == .plan)
        #expect(result.buffer.state == .complete)
        #expect(result.buffer.rows == [[.text(SwitchedPlanConnection.planXML)]])
        #expect(!result.offersSaveForReplay)
        #expect(!result.canLoadMore)
        #expect(result.exportSource(session: session).query == nil)
        await result.resolveEditing(
            objects: [SchemaObject(kind: .table, name: "orders")], catalog: SchemaCatalog(session: session)
        )
        #expect(!result.editing.canEdit)
        #expect(!result.editing.canInsert)
    }

    /// The document is read into steps, and saved as it came.
    @Test func explainShowsTheStepsOfThePlan() async throws {
        let document = try PlanPicture.document("index-lookup", in: "mssql2022")
        let session = session(on: SwitchedPlanConnection(plan: document))

        let result = try await explain("SELECT * FROM orders WHERE customer_id = 5", on: session)

        guard case .plan(_, let outline)? = result.plan?.reading else {
            Issue.record("\(String(describing: result.plan?.reading))")
            return
        }
        #expect(outline.items.map(\.text.action) == [
            "Joins row by row", "Finds rows by index orders_customer_id", "50 × Fetches the matching rows",
        ])
        #expect(result.buffer.originalPlan.fileExtension == "sqlplan")
    }

    /// Only what the server did tells whether the values are in the plan.
    @Test(arguments: [true, false])
    func aPlanWithoutTheValuesSaysSo(leavesOutValues: Bool) async throws {
        let planXML = try PlanPicture.document("index-lookup", in: "mssql2022")
        let session = session(on: SwitchedPlanConnection(plan: planXML, leavesOutValues: leavesOutValues))
        let document = EditorDocument(title: "Plan", text: "SELECT * FROM orders WHERE customer_id = :id")
        document.parameters.inputs[":id"] = ParameterInput(type: .integer, text: "5")
        document.explain(on: session, presenter: nil)
        while document.isRunning { try await Task.sleep(for: .milliseconds(5)) }

        let plan = try #require(document.results.first?.plan)
        #expect(plan.isForAnyValue == leavesOutValues && plan.holdsParameterValues == !leavesOutValues)
        #expect(plan.differencesFromRun.contains("Estimated without the parameter values") == leavesOutValues)
        #expect(plan.canBeMeasured)
        let namesMeasuring = plan.valuesNote?.hasSuffix("Run and Measure uses your values.") ?? false
        #expect(namesMeasuring == leavesOutValues)
    }

    /// On production, where a DELETE that runs is asked about and, with no
    /// one to ask, refused.
    @Test func thePlanOfAWriteIsShownWithoutAsking() async throws {
        let connection = SwitchedPlanConnection()

        let result = try await explain("DELETE FROM orders", on: session(on: connection))

        #expect(result.buffer.state == .complete)
        #expect(connection.batches == ["SET SHOWPLAN_XML ON", "DELETE FROM orders", "SET SHOWPLAN_XML OFF"])
        // The run log must not read as if the DELETE had run.
        #expect(result.label(driver: .sqlserver) == "EXPLAIN DELETE FROM orders")
    }

    @Test func aRefusalIsShownAsTheResult() async throws {
        let connection = SwitchedPlanConnection()
        connection.reportTransactionState(.open)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let refusals: [(String, any Error)] = [
            ("SELECT 1", PlanRefusedOnSessionState.openTransaction), ("SET NOCOUNT ON", PlanRequestRefused.hasNoPlan),
        ]
        for (sql, refusal) in refusals {
            let result = try await explain(sql, on: session)
            #expect(result.buffer.state == .failed(refusal.localizedDescription))
        }
        #expect(connection.batches.isEmpty)
    }

    @Test func cancelFreesTheTabWhileThePlanWaits() async throws {
        let held = HeldStatement("INSERT")
        let connection = SwitchedPlanConnection(hold: held.hold)
        let session = session(on: connection)
        let turn = try await session.gate.enter(.csvImport, alone: true)
        let document = EditorDocument(title: "Plan", text: "SELECT 7")
        document.explain(on: session, presenter: nil)
        try await until { session.gate.queuedCount == 1 }

        document.cancel()

        try await until { await !document.isRunning }
        #expect(session.gate.queuedCount == 0)
        turn?.leave()
        #expect(connection.batches.isEmpty)
    }
}

@MainActor
@Suite("EditorDocument write approval")
struct EditorDocumentWriteApprovalTests {
    private struct CountingPrompter: WritePrompter {
        let prompts: PromptLog

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            prompts.append(prompt.level)
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    private final class PromptLog: @unchecked Sendable {
        private let lock = NSLock()
        private var levels: [DangerLevel] = []
        var all: [DangerLevel] { lock.withLock { levels } }
        func append(_ level: DangerLevel) { lock.withLock { levels.append(level) } }
    }

    @Test func productionRunPromptsOnceForBatch() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-editor-gate-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path, name: "Orders"), isProduction: true)
        for try await _ in session.connection.execute("CREATE TABLE t (x INTEGER)") {}

        let log = PromptLog()

        let document = EditorDocument(
            title: "Batch",
            text: "INSERT INTO t VALUES (1);\nINSERT INTO t VALUES (2);\nDELETE FROM t WHERE x = 1;\nSELECT count(*) FROM t;"
        )
        await withCheckedContinuation { continuation in
            document.run(.all, on: session, presenter: CountingPrompter(prompts: log)) { continuation.resume() }
        }

        #expect(log.all == [.typedConfirm(objectName: "Orders", reason: .batchOnProduction(count: 3))])
        #expect(document.results.count == 4)
        #expect(document.results.last?.buffer.rows == [[.int(1)]])
        await manager.close(session.id)
    }
}
