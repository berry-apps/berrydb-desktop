import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Sentences and words for plans of MySQL and MariaDB, cut down to what the
/// words depend on.
@MainActor
@Suite("Words for MySQL plans", .serialized)
struct MySQLPlanWordingTests {
    private func read(
        _ document: String, of statement: String
    ) async throws -> (words: PlanSummaryText, outline: PlanOutline) {
        let raw = RawPlan(
            format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(document)]]
        )
        let objects = ["orders", "customers"].map { SchemaObject(kind: .table, name: $0, database: "shop") }
        let schema = PlanSchema(tables: ["orders": .init(columns: ["id", "product_id"], indexedFirst: ["id"])])
        guard case .plan(let summary, let outline) = await PlanResult.read(
            raw, statement: statement, objects: objects, schema: schema, driver: .mysql
        ) else { throw CocoaError(.fileReadCorruptFile) }
        return (PlanSummaryText(summary, engine: "MySQL"), outline)
    }

    private let scan = """
        {"operation": "Table scan on orders", "access_type": "table", "schema_name": "shop", "table_name": "orders", \
        "estimated_rows": 96270, "estimated_total_cost": 9779.25}
        """

    private func number(_ value: Double) -> String { PlanNumberText.count(value) }

    @Test func aWholeReadGivesTheNumberOfRows() async throws {
        let plan = """
            {"json_schema_version": "2.1", "query_plan": {"operation": "Filter: (orders.product_id = 7)", \
            "access_type": "filter", "condition": "(orders.product_id = 7)", "estimated_rows": 9627, \
            "estimated_total_cost": 9779.25, "inputs": [\(scan)]}}
            """
        let (words, outline) = try await read(plan, of: "SELECT * FROM orders WHERE product_id = 7")
        #expect(words.headline == "Reads every row of orders.")
        #expect(words.notes == ["The table has about \(number(96_270)) rows, by the server's estimate."])
        #expect(words.advice?.contains("product_id") == true)
        #expect(outline.items.map(\.text.action) == ["Keeps the rows that match", "Reads every row"])
        #expect(outline.items.map { $0.numbers?.rows } == [number(9_627), number(96_270)])
        #expect(!outline.hasShares && outline.totalCost == nil)
        #expect(outline.items[0].copiedLines == [
            "Filter: (orders.product_id = 7)  (cost=\(number(9_779)) rows=\(number(9_627)))",
            "condition: (orders.product_id = 7)",
        ])
        #expect(outline.items[1].copiedLines == ["Table scan on orders  (cost=\(number(9_779)) rows=\(number(96_270)))"])
    }

    @Test func aReadThatCanEndEarlySaysSo() async throws {
        let words = try await read(scan, of: "SELECT * FROM orders LIMIT 10").words
        #expect(words.headline == "Reads orders row by row, without an index.")
        #expect(words.notes == ["That is about \(number(96_270)) rows if it goes on to the end."])
    }

    @Test func anAnswerThatIsThereBeforehand() async throws {
        let plan = #"{"query_block": {"select_id": 1, "message": "Impossible WHERE"}}"#
        let (words, outline) = try await read(plan, of: "SELECT * FROM orders WHERE 1 = 0")
        #expect(words.headline == "The server read everything it needs while planning, so no table is left to read.")
        #expect(outline.items[0].text.native == "Impossible WHERE")
        #expect(try await read(plan, of: "SELECT 1").words.headline == "This plan reads no ordinary table.")
    }

    /// Nothing is known of what the statement works out.
    @Test func aStatementWithoutATable() async throws {
        let plan = #"{"query_block": {"select_id": 1, "message": "No tables used"}}"#
        #expect(try await read(plan, of: "SELECT SLEEP(5)").outline.items[0].text.action == "Works out values without a table")
        let insert = """
            {"operation": "Insert into orders", "access_type": "insert_values", "table_name": "orders", "schema_name": "shop", \
            "inputs": [{"operation": "Rows fetched before execution", "access_type": "rows_fetched_before_execution"}]}
            """
        #expect(try await read(insert, of: "INSERT INTO orders VALUES (1, 2)").outline.items[1].text.action
            == "Takes values written in the statement")
    }

    /// The query blocks name a step by one word, so the table and the index
    /// are added to a copied line.
    @Test func theStepsOfAnOlderServer() async throws {
        let plan = """
            {"query_block": {"nested_loop": [
            {"table": {"table_name": "c", "access_type": "ALL", "rows_examined_per_scan": 2000, "rows_produced_per_join": 2000, \
            "cost_info": {"prefix_cost": "202.25"}}},
            {"table": {"table_name": "o", "access_type": "ref", "key": "by_customer", "rows_examined_per_scan": 50, \
            "rows_produced_per_join": 100000, "cost_info": {"prefix_cost": "35363.92"}}}]}}
            """
        let (words, outline) = try await read(plan, of: "SELECT * FROM customers c JOIN orders o ON o.customer_id = c.id")
        #expect(words.headline == "Reads customers row by row, without an index.")
        #expect(words.notes == ["That is about \(number(2_000)) rows if it goes on to the end.", "The other table is searched by index."])
        #expect(outline.items.map(\.text.native) == ["nested_loop", "ALL", "ref"])
        #expect(outline.items[2].text.action == "≤ \(number(2_000)) × Finds rows by index by_customer")
        #expect(outline.items[2].numbers?.amount == "–")
        #expect(outline.items[2].copiedLines.first == "ref using by_customer on orders o  (rows=50)")
    }

    /// Every step of the recorded plans has words of its own.
    @Test func everyStepHasWords() async throws {
        let paths = """
            Stream results|stream;Deduplicate rows sorted by row ID|rowid_union;Intersect rows sorted by row ID|rowid_intersection;\
            Remove duplicates from input grouped on x|remove_duplicates_from_groups;Append|append;\
            Materialize CTE noted if needed|materialize;Sort: x|sort;Group aggregate: count(0)|aggregate;\
            Aggregate using temporary table|temp_table_aggregate;Window aggregate: rank() OVER ()|window;Limit: 5 row(s)|limit;\
            Zero rows (Impossible WHERE)|zero_rows;Insert into t|insert_values;Replace into t|replace_values;\
            Count rows in orders|count_rows;Union materialize with deduplication|materialize;\
            Except materialize with deduplication|materialize
            """
        var actions: [String] = []
        for path in paths.split(separator: ";") {
            let parts = path.split(separator: "|")
            let (_, outline) = try await read(
                #"{"operation": "\#(parts[0])", "access_type": "\#(parts[1])", "table_name": "orders", "schema_name": "shop"}"#, of: "SELECT 1"
            )
            actions.append(outline.items[0].text.action)
        }
        #expect(actions == [
            "Passes the rows on", "Combines several index searches", "Keeps the rows in common", "Removes duplicates",
            "Puts several results together", "Builds a result that other steps read", "Sorts the rows", "Groups the rows",
            "Groups the rows", "Works out window functions", "Stops after enough rows",
            "Has its rows before the steps run", "Adds rows", "Adds, changes or deletes rows", "Counts the rows",
            "Puts several results together", "Compares the rows of two queries",
        ])
    }

    private func buffer(_ document: String) async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns([ColumnMeta(name: "EXPLAIN", declaredType: "")]))
            continuation.yield(.rows([[.text(document)]]))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    @Test func theDocumentIsSavedAsJSON() async {
        let plan = await buffer("{\n}").originalPlan
        #expect(plan.fileExtension == "json" && plan.text == "{\n}")
    }

    /// Saved only on request (`ViewSnapshot`).
    @Test func pictures() async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true),
            dialect: TestSQLDialect(), driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../BerryCore/Tests/Plans/Fixtures")
        for (server, name, statement) in [
            ("mysql84", "scan-filter", "SELECT * FROM orders WHERE product_id = 7"),
            ("mysql84", "join-of-three-tables", "SELECT * FROM orders o JOIN customers c ON 1 JOIN products p ON 1"),
            ("mysql2610", "join-of-three-tables", "SELECT * FROM orders o JOIN customers c ON 1 JOIN products p ON 1"),
            ("mariadb118", "join-of-three-tables", "SELECT * FROM orders o JOIN customers c ON 1 JOIN products p ON 1"),
            ("mysql2610", "group", "SELECT product_id FROM orders GROUP BY 1"),
            ("mysql2610", "never", "SELECT * FROM orders WHERE 1 = 0"),
        ] {
            let answers = try String(contentsOf: fixtures.appendingPathComponent("\(server).txt"), encoding: .utf8)
                .components(separatedBy: "\n== ")
            let answer = try #require(answers.first { $0.hasPrefix("\(name) ") })
            let document = String(answer.drop { $0 != "{" })
            let raw = RawPlan(
                format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(document)]]
            )
            var plan = PlanResult(statement: statement, session: session, missingRowLimit: 1_000)
            plan.reading = await PlanResult.read(
                raw, statement: statement,
                objects: ["orders", "customers", "products"].map { SchemaObject(kind: .table, name: $0, database: "shop") },
                schema: PlanSchema(tables: ["orders": .init(columns: ["id", "product_id"], indexedFirst: ["id"])]), driver: .mysql
            )
            try await ViewSnapshot.write(
                "plan-\(server)-\(name)", size: NSSize(width: 1_100, height: 360),
                PlanResultView(plan: plan, buffer: buffer(document), showsOriginal: false)
            )
        }
    }
}
