import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Plans of MySQL and MariaDB")
struct MySQLPlanReaderTests {
    private typealias Finding = PlanSummary.Finding

    private func answer(_ name: String, on server: String) throws -> (plan: RawPlan, sql: String) {
        let statement = try #require(MySQLPlanWorkload.statements.first { $0.name == name })
        let answer = try #require(try MySQLPlanFixture.all[server]?.get().answers[name])
        return (answer.plan, statement.sql)
    }

    private func read(_ name: String, on server: String) throws -> (graph: PlanGraph, summary: PlanSummary) {
        let (plan, sql) = try answer(name, on: server)
        guard case .plan(let graph, let summary)? = MySQLPlanWorkload.read(plan, of: sql) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: ["plan": "\(name) \(server)"])
        }
        return (graph, summary)
    }

    /// One line for each step: how deep it is, what it does and with what.
    private func outline(_ graph: PlanGraph) -> [String] {
        graph.steps.map { step in
            let index = switch step.object?.index {
            case .named(let name, _)?: " by \(name)"
            case .primaryKey?: " by key"
            default: ""
            }
            let runs = graph.repeats[step.id].map { " x\(Int($0.times))" } ?? ""
            return String(repeating: "  ", count: step.depth) + "\(step.operation)"
                + (step.object.map { " \($0.name)\(index)" } ?? "") + runs
        }
    }

    // MARK: What the summary says

    @Test(arguments: MySQLPlanFixture.servers)
    func everyAnswerIsRead(server: String) throws {
        for statement in MySQLPlanWorkload.statements {
            let (graph, summary) = try read(statement.name, on: server)
            #expect(!graph.steps.contains { $0.operation == .unknown }, "\(statement.name)")
            #expect(summary.unmatched.isEmpty, "\(statement.name): \(summary.unmatched)")
            #expect(graph.kind == .estimated && graph.weights == .noNumbers)
        }
    }

    /// The server counted the rows while it ran the statement. What a sentence
    /// says about an amount has to agree with that.
    @Test(arguments: MySQLPlanFixture.servers)
    func noSentenceContradictsTheCounters(server: String) throws {
        let fixture = try #require(try MySQLPlanFixture.all[server]?.get())
        #expect(fixture.contradictions == [])
        #expect(fixture.wholeReads >= 4)
    }

    private static let everywhere: [(String, Finding)] = [
        ("scan", .readsEveryRow(of: "orders")),
        ("scan-filter", .readsEveryRow(of: "orders")),
        ("sort", .readsEveryRow(of: "orders")),
        ("scan-limit", rowByRow("orders")),
        ("scan-filter-limit", rowByRow("orders")),
        ("sort-limit", rowByRow("orders")),
        ("group", rowByRow("orders")),
        ("window", rowByRow("orders")),
        ("partitions-pruned", rowByRow("events")),
        ("partition-named", rowByRow("events")),
        ("empty-table", rowByRow("empty_table")),
        ("key-missing", .settledBeforehand),
        ("largest", .settledBeforehand),
        ("never", .settledBeforehand),
        ("index-lookup", finds("orders", .named("orders_customer_id", coversTheRead: false))),
        ("index-lookup-filter", finds("orders", .named("orders_customer_id", coversTheRead: false))),
        ("index-range", finds("orders", .named("orders_customer_id", coversTheRead: false))),
        ("key-range", finds("orders", .primaryKey)),
        ("or-two-indexes", finds("orders", nil)),
        ("fulltext", finds("articles", .named("articles_body", coversTheRead: false))),
        ("index-only", .readsEveryEntry(index: "orders_customer_id", table: "orders")),
        ("key-order-limit", along("PRIMARY", covers: false)),
        ("group-index", along("orders_customer_id", covers: true)),
        ("view-group", along("orders_customer_id", covers: true)),
        ("view", finds("orders", .named("orders_customer_id", coversTheRead: false))),
        ("join-lookups", rowByRow("customers", others: 1)),
        ("join-limit", rowByRow("customers", others: 1)),
        ("join-self", rowByRow("customers")),
        ("derived-limit", rowByRow("orders", others: 1)),
        ("subquery-value", rowByRow("products", "orders")),
        ("common-table-read-twice", rowByRow("orders")),
        ("update", rowByRow("orders")),
        ("update-commented", rowByRow("orders")),
        ("update-key", finds("orders", .primaryKey)),
        ("delete", rowByRow("orders")),
        ("insert", .readsNoTable),
        ("replace", .readsNoTable),
    ]

    private static func rowByRow(_ names: String..., others: Int = 0) -> Finding {
        .readsRowByRow(.init(names: names, mayRepeatNames: false, othersSearched: others, indexes: []))
    }

    private static func along(_ index: String, covers: Bool) -> Finding {
        .readsAlongIndex(.init(index: index, table: "orders", others: 0, coversTheRead: covers))
    }

    private static func finds(_ table: String, _ index: PlanIndex?) -> Finding {
        .findsRows(.init(names: [table], index: index, range: nil))
    }

    @Test(arguments: MySQLPlanFixture.servers)
    func theSummarySaysHowTheTablesAreRead(server: String) throws {
        for (name, finding) in Self.everywhere {
            #expect(try read(name, on: server).summary.finding == finding, "\(name)")
        }
    }

    /// The access paths do not say which row was fetched beforehand, and
    /// MariaDB can give the value of a subquery without reading again.
    @Test func whereTheServersDiffer() throws {
        for server in ["mysql84", "mariadb118"] {
            #expect(try read("key-lookup", on: server).summary.finding == Self.finds("orders", .primaryKey))
            #expect(try read("count", on: server).summary.finding == Self.along("orders_customer_id", covers: true))
        }
        #expect(try read("key-lookup", on: "mysql2610").summary.finding == .settledBeforehand)
        #expect(try read("count", on: "mysql2610").summary.finding == .readsEveryRow(of: "orders"))

        for server in ["mysql84", "mysql2610"] {
            #expect(try read("subquery-in-output", on: server).summary.finding
                == .readsAgain(.init(what: .table("orders"), forEachRowOf: "products")))
        }
        #expect(try read("subquery-in-output", on: "mariadb118").summary.finding == Self.rowByRow("orders", others: 1))
    }

    @Test(arguments: MySQLPlanFixture.servers)
    func theSummaryHasTheRowsOfOneRead(server: String) throws {
        let summary = try read("scan-filter", on: server).summary
        #expect(summary.hasEstimates)
        #expect((90_000...110_000).contains(try #require(summary.rowsToTheEnd)))
        #expect(summary.advice?.column == "product_id")
        #expect(try read("join-no-index", on: server).summary.rowsToTheEnd == nil)
        #expect(try read("index-only", on: server).summary.rowsToTheEnd == nil)
        // Read again for each product.
        #expect(try read("subquery-in-output", on: server).summary.rowsToTheEnd == nil)
        #expect(try read("update", on: server).summary.hidesTriggers)
    }

    // MARK: Steps

    @Test func theStepsOfAJoin() throws {
        #expect(outline(try read("join-lookups", on: "mysql84").graph) == [
            "nestedLoop", "  fullScan customers", "  indexSeek orders by orders_customer_id x2000",
        ])
        #expect(outline(try read("join-lookups", on: "mysql2610").graph) == [
            "nestedLoop", "  fullScan customers", "  indexSeek orders by orders_customer_id x2000",
        ])
        #expect(outline(try read("join-lookups", on: "mariadb118").graph) == [
            "nestedLoop", "  fullScan customers", "  indexSeek orders by orders_customer_id x2000",
        ])
        // The buffer of the join is filled a few times, not once for a row.
        #expect(outline(try read("join-no-index", on: "mysql84").graph) == [
            "nestedLoop", "  fullScan products", "  fullScan customers",
        ])
        #expect(outline(try read("join-no-index", on: "mariadb118").graph) == [
            "nestedLoop", "  fullScan products", "  fullScan customers",
        ])
    }

    /// The numbers are the server's own; what it does not state is missing.
    @Test func theNumbersOfAJoin() throws {
        let old = try read("join-lookups", on: "mysql84").graph.steps
        #expect(old[0].estimate?.cost != nil && old[1].estimate?.cost != nil && old[2].estimate?.cost == nil)
        #expect(old[0].estimate?.cost.map { String($0) } == old[2].value("prefix_cost"))
        #expect(old.allSatisfy { ($0.estimate?.rows ?? 0) > 0 })

        let new = try read("join-lookups", on: "mysql2610").graph.steps
        #expect(new.allSatisfy { $0.estimate?.cost != nil })

        let maria = try read("join-lookups", on: "mariadb118").graph.steps
        #expect(maria[0].estimate == nil && maria[1].estimate?.cost != nil && maria[2].estimate?.cost == nil)
        // Nothing groups through a temporary table at a stated cost.
        #expect(try read("group", on: "mysql2610").graph.steps.map { $0.estimate == nil } == [true, true, false])
    }

    @Test func resultsThatAreBuiltFirst() throws {
        #expect(outline(try read("derived-join", on: "mysql84").graph) == [
            "nestedLoop", "  fullScan products", "  temporaryIndexSeek t x500", "    subquery", "      aggregate",
            "        fullScan orders",
        ])
        #expect(outline(try read("derived-join", on: "mariadb118").graph) == [
            "nestedLoop", "  fullScan products", "  temporaryIndexSeek <derived2> x500", "    subquery", "      sort",
            "        group", "          fullScan orders",
        ])
        #expect(outline(try read("subquery-in-output", on: "mysql2610").graph) == [
            "group", "  indexSeek products by key", "  aggregate", "    group", "      fullScan orders",
        ])
        let subquery = try read("subquery-in-output", on: "mysql84").graph.steps.last
        #expect(subquery?.role == .expression(name: "") && subquery?.value("dependent") == "true")
    }

    /// The plan does not tell how many rounds there are.
    @Test(arguments: MySQLPlanFixture.servers)
    func aRecursiveQueryReadsAgain(server: String) throws {
        let (graph, summary) = try read("recursive-no-index", on: server)
        let scan = try #require(graph.steps.last { $0.object?.name == "customers" })
        #expect(scan.operation == .fullScan && scan.estimate?.runs == nil && summary.rowsToTheEnd == nil)
    }

    /// The first row of the table form is read once, about the others the
    /// server says nothing.
    @Test(arguments: MySQLPlanFixture.servers)
    func aSubqueryOfAnUpdateIsReadAgain(server: String) throws {
        let (graph, summary) = try read("update-subquery", on: server)
        let scan = try #require(graph.steps.last)
        #expect(scan.operation == .fullScan && scan.object?.name == "orders" && scan.estimate?.runs == nil)
        #expect(summary.rowsToTheEnd == nil && summary.finding == Self.rowByRow("orders", others: 1))
    }

    @Test func anUpdateOfTwoTablesShowsTheJoin() throws {
        for server in MySQLPlanFixture.servers {
            let steps = try read("update-join", on: server).graph.steps
            let join = try #require(steps.first { $0.operation == .nestedLoop })
            #expect(steps.filter { $0.object?.kind == .table && $0.operation != .modify }.allSatisfy {
                $0.depth > join.depth
            })
        }
    }

    /// MariaDB before 11 does not say how often.
    @Test func aTableFurtherInWithoutTheNumberOfRuns() {
        let text = """
            {"query_block": {"nested_loop": [{"table": {"table_name": "c", "access_type": "ALL", "rows": 2000}}, \
            {"table": {"table_name": "o", "access_type": "ALL", "rows": 900}}]}}
            """
        guard case .plan(let graph, _)? = document(text, of: "SELECT * FROM customers c JOIN orders o") else {
            Issue.record("no plan")
            return
        }
        #expect(graph.steps.map { $0.estimate?.runs } == [nil, 1, nil])
    }

    /// The order of the primary key is asked for here.
    @Test func anUpdateAlongThePrimaryKey() {
        let update = #"{"query_block": {"table": {"update": true, "table_name": "orders", "access_type": "index", "key": "PRIMARY"}}}"#
        for (order, finding) in [("", Self.rowByRow("orders")), (" ORDER BY id LIMIT 5", Self.along("PRIMARY", covers: false))] {
            #expect(MySQLPlanWorkload.finding(RawPlan(
                format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(update)]]
            ), of: "UPDATE orders SET total = 0" + order) == finding)
        }
    }

    @Test func emptyingATableHasNoSteps() {
        let columns = ["id", "select_type", "table", "Extra"].map { ColumnMeta(name: $0, declaredType: "") }
        let row: [BerryValue] = [.int(1), .text("SIMPLE"), .null, .text("Deleting all rows")]
        #expect(MySQLPlanWorkload.read(RawPlan(format: .mysqlJSON, columns: columns, rows: [row]), of: "DELETE FROM stock") == .noSteps)
        #expect(document(#"{"query_block": {"select_id": 1, "table": {"message": "Deleting all rows"}}}"#) == .noSteps)
    }

    // MARK: Proof

    private func document(_ text: String, of statement: String = "SELECT * FROM orders") -> PlanReading? {
        MySQLPlanWorkload.read(
            RawPlan(format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(text)]]),
            of: statement
        )
    }

    private func finding(table: String, of statement: String = "SELECT * FROM orders") -> Finding? {
        guard case .plan(_, let summary)? = document(#"{"query_block": {"table": {\#(table)}}}"#, of: statement) else { return nil }
        return summary.finding
    }

    @Test func aWholeReadNeedsTheStatementAndThePlan() {
        let scan = #""table_name": "orders", "access_type": "ALL", "rows_examined_per_scan": 900"#
        #expect(finding(table: scan) == .readsEveryRow(of: "orders"))
        #expect(finding(table: scan, of: "SELECT * FROM shop.orders") == Self.rowByRow("orders"))
        #expect(finding(table: scan, of: "SELECT DISTINCT 1 FROM orders") == Self.rowByRow("orders"))
        #expect(finding(table: scan, of: "SELECT * FROM orders WHERE RAND() < 0") == Self.rowByRow("orders"))
        #expect(finding(table: scan, of: "SELECT * FROM orders PARTITION (p1)") == Self.rowByRow("orders"))
        // All partitions can be left out, or some of them.
        #expect(finding(table: scan.replacingOccurrences(of: "900", with: "1")) == Self.rowByRow("orders"))
        #expect(finding(table: scan + #", "partitions": ["p1"]"#) == Self.rowByRow("orders"))
        // The index can be another one for each row.
        #expect(finding(table: scan + #", "range_checked_for_each_record": "index map: 0x1""#) != .readsEveryRow(of: "orders"))
    }

    /// 9.5 to 9.7 do not tell which partitions they leave out.
    @Test func withoutWordOfPartitionsAConditionCanLeaveSomeOut() throws {
        for (name, isWhole) in [("scan", true), ("scan-filter", false)] {
            let (plan, sql) = try answer(name, on: "mysql2610")
            guard case .text(let text)? = plan.rows.first?.first else { return }
            for (version, expected) in [("2.1", true), ("2.0", isWhole)] {
                let text = text.replacingOccurrences(of: #""json_schema_version": "2.1""#, with: #""json_schema_version": "\#(version)""#)
                guard case .plan(_, let summary)? = document(text, of: sql) else {
                    Issue.record("no plan")
                    return
                }
                #expect(summary.finding == (expected ? .readsEveryRow(of: "orders") : Self.rowByRow("orders")))
            }
        }
    }

    @Test func aNameThatIsNotKnownIsSaid() {
        let scan = #""table_name": "o", "access_type": "ALL", "rows_examined_per_scan": 900"#
        guard case .plan(_, let summary)? = document(#"{"query_block": {"table": {\#(scan)}}}"#, of: "SELECT * FROM other.v") else {
            Issue.record("no plan")
            return
        }
        #expect(summary.unmatched == ["o"])
    }

    /// Which of the two is meant is not looked into.
    @Test func namesThatDifferOnlyInCaseAreNotMatched() {
        func meaning(of table: String) -> PlanNames.Meaning {
            PlanNames(
                statement: "SELECT * FROM \(table)",
                objects: ["Orders", "orders", "stock"].map { SchemaObject(kind: .table, name: $0, database: "shop") },
                driver: .mysql
            ).meaning(of: table)
        }
        #expect(meaning(of: "orders") == .unmatched && meaning(of: "stock") == .table("stock"))
    }

    /// What only MySQL writes behind the name of a table.
    @Test(arguments: [
        ("SELECT * FROM orders o USE INDEX (orders_customer_id) WHERE id = 1", false),
        ("SELECT * FROM customers c STRAIGHT_JOIN orders o ON o.customer_id = c.id", false),
        ("SELECT * FROM `shop`.`orders` `o` FOR UPDATE", false),
        ("UPDATE IGNORE orders o SET total = 1", true),
        ("INSERT INTO stock SELECT id, 1 FROM orders o ON DUPLICATE KEY UPDATE amount = 1", true),
    ])
    func theNamesOfTheStatementAreFound(statement: String, writes: Bool) {
        let scan = #""table_name": "o", "access_type": "ALL", "rows_examined_per_scan": 900"#
        guard case .plan(_, let summary)? = document(#"{"query_block": {"table": {\#(scan)}}}"#, of: statement) else {
            Issue.record("no plan")
            return
        }
        #expect(summary.finding == Self.rowByRow("orders") && summary.unmatched.isEmpty)
        #expect(summary.hidesTriggers == writes)
    }

    @Test func noIndexIsSuggestedOnALongText() {
        let types = ["id": "int", "amount": "int", "code": "varchar(20)", "body": "longtext", "data": "json"]
        let table = PlanSchema.Table(TableDetail(
            ref: TableRef(database: "shop", name: "orders"),
            columns: types.map { ColumnInfo(name: $0, declaredType: $1, isNullable: true, defaultValue: nil, isPrimaryKey: $0 == "id") },
            indexes: [], foreignKeys: []
        ), driver: .mysql)
        func advice(_ column: String, _ value: String = "'x'") -> String? {
            let scan = #"{"query_block": {"table": {"table_name": "orders", "access_type": "ALL", "rows_examined_per_scan": 900}}}"#
            let raw = RawPlan(format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(scan)]])
            guard case .plan(_, let summary)? = PlanReader.read(
                raw, statement: "SELECT * FROM orders WHERE \(column) = \(value)", objects: MySQLPlanWorkload.objects,
                schema: PlanSchema(tables: ["orders": table]), driver: .mysql
            ) else { return nil }
            return summary.advice?.column
        }
        #expect(["id", "code", "body", "data"].map { advice($0) } == [nil, "code", nil, nil])
        // Compared as two numbers, for which the server does not use the index.
        #expect(advice("code", "7") == nil && advice("amount", "7") == "amount")
    }

    // MARK: What is no plan

    @Test(arguments: MySQLPlanFixture.servers)
    func aDocumentThatEndsEarlyIsRefused(server: String) throws {
        let (plan, sql) = try answer("subquery-in-output", on: server)
        guard case .text(let text)? = plan.rows.first?.first else { return }
        for length in stride(from: 0, to: text.count - 1, by: 97) {
            #expect(document(String(text.prefix(length)), of: sql) == .unreadable(.notWellFormed), "\(length)")
        }
    }

    @Test func aDocumentOfAnotherShapeIsRefused() {
        #expect(document("[]") == .unreadable(.notWellFormed))
        #expect(document("{}") == .unreadable(.missing("query_block")))
        #expect(document(#"{"query_plan": {"access_type": "table"}}"#) == .unreadable(.missing("operation")))
        #expect(document(#"{"operation": "Filter: x", "more": [{"operation": "Table scan"}]}"#) == .unreadable(.stepsLost))
    }

    /// Thousands of nested subqueries, which must not use up the stack.
    @Test func aDeepDocumentIsRead() {
        let depth = 300
        let open = #"{"table": {"table_name": "t", "access_type": "ALL", "materialized_from_subquery": {"query_block": "#
        let text = #"{"query_block": "# + String(repeating: open, count: depth) + #"{"message": "No tables used"}"#
            + String(repeating: "}}}", count: depth) + "}"
        guard case .plan(let graph, _)? = document(text) else {
            Issue.record("no plan")
            return
        }
        #expect(graph.steps.count == 2 * depth + 1)
    }

    @Test func aTypedExplainIsAPlanOnlyInJSON() {
        let columns = [ColumnMeta(name: "EXPLAIN", declaredType: "")]
        func isPlan(_ cell: String, _ statement: String, _ columns: [ColumnMeta]) -> Bool {
            PlanReader.isPlan(columns, [[.text(cell)]], of: statement, driver: .mysql)
        }
        #expect(isPlan(#"{"query_block": {}}"#, "EXPLAIN FORMAT=JSON SELECT 1", columns))
        #expect(!isPlan("-> Table scan on t", "EXPLAIN FORMAT=TREE SELECT * FROM t", columns))
        #expect(!isPlan("1", "EXPLAIN SELECT 1", [ColumnMeta(name: "id", declaredType: "")]))
        // It ran, and the reader says that nothing did.
        #expect(!isPlan(#"{"query_plan": {}}"#, "EXPLAIN ANALYZE FORMAT=JSON SELECT 1", columns))
        #expect(!isPlan(#"{"query_block": {}}"#, "SELECT x AS `EXPLAIN` FROM t", columns))
    }
}
