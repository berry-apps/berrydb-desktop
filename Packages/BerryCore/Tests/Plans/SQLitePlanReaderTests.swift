import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("SQLite plan reader")
struct SQLitePlanReaderTests {
    // MARK: Tree

    @Test func everyRootAndLevelIsKeptInOrder() {
        let steps = SQLitePlan.steps(
            """
            CO-ROUTINE s
              SCAN orders
              USE TEMP B-TREE FOR GROUP BY
            SCAN s
            SEARCH c USING INTEGER PRIMARY KEY (rowid=?)
            """,
            of: "SELECT * FROM (SELECT customer_id, count(*) FROM orders GROUP BY 1) s JOIN customers c ON c.id = s.customer_id"
        )

        #expect(steps.map(\.id) == [0, 1, 2, 3, 4])
        #expect(steps.map(\.parent) == [nil, 0, 0, nil, nil])
        #expect(steps.map(\.depth) == [0, 1, 1, 0, 0])
        #expect(steps.map(\.operation) == [.subquery, .fullScan, .sort, .fullScan, .indexSeek])
        #expect(steps.map { $0.object?.kind } == [nil, .table, nil, .derived, .table])
    }

    private func row(_ id: BerryValue, _ parent: BerryValue, _ detail: BerryValue = .text("SCAN t")) -> [BerryValue] {
        [id, parent, .int(0), detail]
    }

    private func read(_ rows: [[BerryValue]], columns: [ColumnMeta] = SQLitePlan.columns) -> PlanReading? {
        PlanReader.read(
            RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows), statement: "SELECT 1", objects: [],
            driver: .sqlite
        )
    }

    @Test func aTreeWithAHoleIsNotShownAsATree() {
        #expect(read([row(.int(1), .int(9))]) == .unreadable(.brokenTree))
        #expect(read([row(.int(1), .int(1))]) == .unreadable(.brokenTree))
        #expect(read([row(.int(1), .int(2)), row(.int(2), .int(1))]) == .unreadable(.brokenTree))
        #expect(read([row(.int(1), .int(0)), row(.int(1), .int(0))]) == .unreadable(.brokenTree))
        #expect(read([row(.int(0), .int(0))]) == .unreadable(.brokenTree))
    }

    @Test func aRowWithoutItsValuesIsUnreadable() {
        #expect(read([row(.null, .int(0))]) == .unreadable(.missing("id")))
        #expect(read([row(.int(1), .text("0"))]) == .unreadable(.missing("parent")))
        #expect(read([row(.int(1), .int(0), .null)]) == .unreadable(.missing("detail")))
        #expect(read([[.int(1)]]) == .unreadable(.missing("id")))
        let other = [ColumnMeta(name: "addr", declaredType: ""), ColumnMeta(name: "opcode", declaredType: "")]
        #expect(read([[.int(1), .text("Init")]], columns: other) == .unreadable(.missing("id")))
    }

    @Test func noRowsAreNoSteps() {
        #expect(read([]) == .noSteps)
        #expect(read([], columns: []) == .noSteps)
    }

    @Test func aPlanAboveTheLimitIsNotRead() {
        let rows = (1...(PlanReader.stepLimit + 1)).map { row(.int(Int64($0)), .int(0)) }
        #expect(read(rows) == .unreadable(.tooLarge))
    }

    @Test func readingEndsWhenNobodyWaitsForIt() async {
        let work = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return SQLitePlan.read("SCAN customers", of: "SELECT * FROM customers")
        }
        let reading = await work.value
        #expect(reading == .unreadable(.cancelled))
    }

    @Test func formatsOfOtherEnginesHaveNoReader() {
        for format in [PlanFormat.postgresText, .mysqlTable, .mysqlTree, .sqlServerShowplanXML] {
            let plan = RawPlan(format: format, columns: SQLitePlan.columns, rows: [])
            #expect(PlanReader.read(plan, statement: "SELECT 1", objects: [], driver: .postgres) == nil)
        }
    }

    @Test func aTypedPlanIsToldFromARowThatLooksLikeOne() {
        let columns = SQLitePlan.columns
        #expect(PlanReader.isPlan(columns, [], of: "-- why\nexplain query plan SELECT 1", driver: .libsql))
        #expect(!PlanReader.isPlan(columns, [], of: "SELECT id, parent, notused, detail FROM explains", driver: .sqlite))
        #expect(!PlanReader.isPlan(Array(columns.prefix(3)), [], of: "EXPLAIN SELECT 1", driver: .sqlite))
        #expect(!PlanReader.isPlan(columns, [], of: "EXPLAIN SELECT 1", driver: .mysql))
    }

    /// Longer than the depth at which a recursive reader ends the process.
    @Test func aDeepTreeIsRead() {
        let rows = (1...10_000).map { row(.int(Int64($0)), .int(Int64($0 - 1))) }
        guard case .plan(let graph, _) = read(rows) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps.last?.depth == 9_999)
    }

    // MARK: Steps

    private func step(_ detail: String, of statement: String = "SELECT * FROM customers") -> PlanStep? {
        SQLitePlan.steps(detail, of: statement).first
    }

    @Test(arguments: [
        ("SCAN customers", PlanOperation.fullScan, PlanIndex?.none, String?.none),
        ("SCAN customers LEFT-JOIN", .fullScan, nil, nil),
        ("SCAN customers USING INDEX i", .fullIndexScan, .named("i", coversTheRead: false), nil),
        ("SCAN customers USING COVERING INDEX i", .fullIndexScan, .named("i", coversTheRead: true), nil),
        ("SEARCH customers USING INDEX i (city=?)", .indexSeek, .named("i", coversTheRead: false), "city=?"),
        ("SEARCH customers USING INDEX i (city=?) LEFT-JOIN", .indexSeek, .named("i", coversTheRead: false), "city=?"),
        ("SEARCH customers USING COVERING INDEX i (a=? AND b>?)", .indexSeek, .named("i", coversTheRead: true), "a=? AND b>?"),
        ("SEARCH customers USING INDEX i (ANY(a) AND b=?)", .indexSeek, .named("i", coversTheRead: false), "ANY(a) AND b=?"),
        ("SEARCH customers USING INTEGER PRIMARY KEY (rowid=?)", .indexSeek, .primaryKey, "rowid=?"),
        ("SEARCH customers USING PRIMARY KEY (k=?)", .indexSeek, .primaryKey, "k=?"),
        ("SEARCH customers USING AUTOMATIC COVERING INDEX (city=?)", .temporaryIndexSeek, .temporary, "city=?"),
        ("SEARCH customers USING AUTOMATIC PARTIAL COVERING INDEX (city=?)", .temporaryIndexSeek, .temporary, "city=?"),
        ("SEARCH customers EXISTS USING INTEGER PRIMARY KEY (rowid=?)", .indexSeek, .primaryKey, "rowid=?"),
        ("SEARCH customers EXISTS USING COVERING INDEX i (a=?)", .indexSeek, .named("i", coversTheRead: true), "a=?"),
        ("SEARCH customers EXISTS USING AUTOMATIC PARTIAL COVERING INDEX (a=?)", .temporaryIndexSeek, .temporary, "a=?"),
        ("SCAN customers EXISTS USING COVERING INDEX i", .fullIndexScan, .named("i", coversTheRead: true), nil),
        ("SCAN customers EXISTS", .fullScan, nil, nil),
        ("SEARCH customers", .searchWithoutCondition, nil, nil),
        ("SEARCH customers USING COVERING INDEX i", .searchWithoutCondition, .named("i", coversTheRead: true), nil),
        ("BLOOM FILTER ON customers (id=?)", .filterBuild, nil, nil),
        ("USING ROWID SEARCH ON TABLE customers FOR IN-OPERATOR", .indexSeek, .primaryKey, nil),
    ])
    func formsThatReadATable(detail: String, operation: PlanOperation, index: PlanIndex?, condition: String?) throws {
        let step = try #require(step(detail))

        #expect(step.operation == operation)
        #expect(step.object == PlanObject(kind: .table, name: "customers", planName: "customers", index: index))
        #expect(step.condition == condition)
        #expect(step.nativeName == detail)
    }

    @Test(arguments: [
        "SCAN CONSTANT ROW", "SCAN 2 CONSTANT ROWS", "SCAN 3-ROW VALUES CLAUSE",
    ])
    func constantRowsAreNoTable(detail: String) throws {
        let step = try #require(step(detail))
        #expect(step.operation == .constant)
        #expect(step.object == nil)
    }

    @Test(arguments: [
        "MERGE (UNION)", "LEFT", "RIGHT", "SETUP", "RECURSIVE STEP", "COMPOUND QUERY", "LEFT-MOST SUBQUERY",
        "UNION ALL", "UNION USING TEMP B-TREE", "LIST SUBQUERY 2", "CORRELATED SCALAR SUBQUERY 1",
        "SCALAR SUBQUERY 1", "REUSE SUBQUERY 1", "MULTI-INDEX OR", "INDEX 1", "RIGHT-JOIN orders", "CREATE BLOOM FILTER",
    ])
    func formsThatGroupSteps(detail: String) {
        #expect(step(detail)?.operation == .group)
    }

    @Test(arguments: ["JUGGLE customers", "SCAN customers BACKWARDS USING MAGIC", "SEARCH customers USING MAGIC", "INDEXES", ""])
    func otherFormsAreUnknown(detail: String) {
        let plan = RawPlan(
            format: .sqliteQueryPlan, columns: SQLitePlan.columns, rows: [[.int(2), .int(0), .int(0), .text(detail)]]
        )
        guard case .plan(let graph, let summary) = PlanReader.read(
            plan, statement: "SELECT * FROM customers", objects: SQLitePlan.objects, driver: .sqlite
        ) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps.map(\.nativeName) == [detail])
        #expect(graph.steps.map(\.operation) == [.unknown])
        #expect(summary.finding == .unknownStep(detail))
    }

    // MARK: Names

    private func names(_ lines: String, _ statement: String, views: [String: String] = [:]) -> [String] {
        SQLitePlan.steps(lines, of: statement, views: views).compactMap { step in
            step.object.map { "\($0.kind) \($0.name)" }
        }
    }

    @Test func namesWithSpacesAreWhole() throws {
        let step = try #require(step(
            "SEARCH order items USING COVERING INDEX ix a b (a b=?)", of: #"SELECT * FROM "order items" WHERE "a b" = 1"#
        ))
        #expect(step.object?.name == "order items")
        #expect(step.object?.index == .named("ix a b", coversTheRead: true))
        #expect(step.condition == "a b=?")
        #expect(names("SCAN my c", "SELECT * FROM customers AS 'my c'") == ["table customers"])
        #expect(names("SCAN order", #"SELECT * FROM "order""#) == ["table order"])
    }

    @Test func anAliasBecomesTheTable() {
        #expect(names("SCAN c\nSEARCH o USING INDEX i (customer_id=?)",
                      "SELECT * FROM customers c JOIN orders AS o ON o.customer_id = c.id") == ["table customers", "table orders"])
        #expect(names("SCAN o x\nSCAN c", #"SELECT * FROM customers c, "orders" AS "o x""#) == ["table orders", "table customers"])
        #expect(names("SCAN c", "UPDATE customers AS c SET name = 'x'") == ["table customers"])
        #expect(names("SCAN c", "SELECT * FROM (customers c JOIN orders o ON c.id = o.customer_id)") == ["table customers"])
        #expect(names("SCAN orders", "SELECT * FROM customers c WHERE c.id IN orders") == ["table orders"])
        #expect(names("SCAN z", "SELECT * FROM orders o JOIN products p ON o.id IS NOT DISTINCT FROM p.id, customers z") == ["table customers"])
        #expect(names("SCAN main.customers", "SELECT * FROM main.customers") == ["table customers"])
        #expect(names("SCAN CUSTOMERS", "SELECT * FROM CUSTOMERS") == ["table customers"])
        #expect(names("SCAN c", "SELECT 1 -- FROM orders c\nFROM customers c") == ["table customers"])
    }

    /// The alias wins over the table that has the same name.
    @Test func anAliasNamedLikeAnotherTable() {
        #expect(names("SCAN orders", "SELECT * FROM customers orders") == ["table customers"])
        // The check of a foreign key would name the real table the same.
        #expect(names("SCAN orders", "DELETE FROM customers AS orders") == ["unmatched orders"])
    }

    @Test func aNameForTwoTablesIsNotMatched() {
        let statement = "SELECT * FROM customers t WHERE id IN (SELECT customer_id FROM orders t)"
        #expect(names("SCAN t\nLIST SUBQUERY 1\n  SCAN t", statement) == ["unmatched t", "unmatched t"])
        #expect(names("SCAN t\nSCAN t", "SELECT * FROM orders t UNION SELECT * FROM orders t") == ["table orders", "table orders"])
    }

    @Test func aSelfJoinIsOneTable() {
        #expect(names("SCAN e\nSEARCH m USING INTEGER PRIMARY KEY (rowid=?)",
                      "SELECT * FROM employees e JOIN employees m ON m.id = e.manager_id") == ["table employees", "table employees"])
    }

    /// Any name in the plan can be an alias inside the view, also one that is
    /// written like a table.
    @Test func aViewWithoutItsDefinitionHidesEveryName() {
        #expect(names("SCAN o\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)", "SELECT * FROM open_orders")
            == ["unmatched o", "unmatched zz"])
        #expect(names("SCAN o\nSEARCH o USING INTEGER PRIMARY KEY (rowid=?)",
                      "SELECT * FROM open_orders v JOIN customers o ON o.id = v.id") == ["unmatched o", "unmatched o"])
        #expect(names("SCAN orders", "SELECT * FROM open_orders") == ["unmatched orders"])
        #expect(names("SCAN customers", "SELECT * FROM open_orders JOIN customers") == ["unmatched customers"])
    }

    @Test func theDefinitionOfAViewTellsItsAliases() {
        func names(_ lines: String, _ statement: String, _ view: String) -> [String] {
            self.names(lines, statement, views: ["open_orders": "CREATE VIEW open_orders \(view)"])
        }
        let join = "SCAN o\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)"
        #expect(names(join, "SELECT * FROM open_orders", "AS SELECT * FROM orders o JOIN customers zz ON zz.id = o.customer_id")
            == ["table orders", "table customers"])
        #expect(names(join, "SELECT * FROM open_orders", "(a, b) AS WITH q AS (SELECT 1) SELECT * FROM orders o, customers zz")
            == ["table orders", "table customers"])
        // The name of another table.
        #expect(names("SCAN orders", "SELECT * FROM open_orders", "AS SELECT * FROM customers orders") == ["table customers"])
        // One name for two tables, inside and outside.
        #expect(names("SCAN o\nSCAN o", "SELECT * FROM open_orders JOIN customers o", "AS SELECT * FROM orders o")
            == ["unmatched o", "unmatched o"])
        // A view that reads something unknown.
        #expect(names("SCAN o", "SELECT * FROM open_orders", "AS SELECT * FROM orders o JOIN elsewhere") == ["unmatched o"])
    }

    /// A list that is out of date can miss a view.
    @Test func aSourceThatIsNotListedHidesNamesLikeAView() {
        #expect(names("SCAN c", "SELECT * FROM new_view JOIN customers c") == ["unmatched c"])
        #expect(names("SCAN aux.customers", "SELECT * FROM aux.customers") == ["unmatched aux.customers"])
        guard case .plan(let graph, _) = SQLitePlan.read("SCAN customers", of: "SELECT * FROM customers", objects: []) else {
            Issue.record("not read")
            return
        }
        #expect(graph.steps[0].object?.kind == .unmatched)
        // Tables of SQLite itself, which no list has.
        #expect(names("SCAN m", "SELECT * FROM sqlite_schema m") == ["table sqlite_schema"])
        // `CREATE TABLE … AS` writes into it under this name.
        #expect(names("SCAN main.sqlite_master", "CREATE TABLE copy AS SELECT * FROM customers") == ["table sqlite_master"])
    }

    // MARK: Results that steps build

    @Test func aBuiltResultIsNoTable() {
        #expect(names("MATERIALIZE orders\n  SCAN customers\nSCAN orders",
                      "WITH orders AS MATERIALIZED (SELECT * FROM customers) SELECT * FROM orders")
            == ["table customers", "derived orders"])
        #expect(names("MATERIALIZE a\n  SCAN customers\nSCAN x\nBLOOM FILTER ON y (id=?)\nSEARCH y USING AUTOMATIC COVERING INDEX (id=?)",
                      "WITH a AS MATERIALIZED (SELECT * FROM customers) SELECT * FROM a x JOIN a y ON x.id = y.id")
            == ["table customers", "derived x", "derived y", "derived y"])
        #expect(names("CO-ROUTINE open_orders\n  SCAN orders\nSCAN q", "SELECT * FROM open_orders q",
                      views: ["open_orders": "CREATE VIEW open_orders AS SELECT DISTINCT total FROM orders"])
            == ["table orders", "derived q"])
        #expect(names("CO-ROUTINE (subquery-2)\n  SCAN orders\nSCAN (subquery-2)", "SELECT row_number() OVER () FROM orders")
            == ["table orders", "derived (subquery-2)"])
    }

    @Test func aRecursiveResultIsReadInsideItself() {
        #expect(names("CO-ROUTINE t\n  SETUP\n    SCAN CONSTANT ROW\n  RECURSIVE STEP\n    SCAN t\nSCAN t",
                      "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 9) SELECT * FROM t")
            == ["derived t", "derived t"])
    }

    /// `WITH x AS (SELECT * FROM customers x) SELECT * FROM x` prints one
    /// line, `SCAN x`, for the table.
    @Test func aNameOfWithIsATableWhenThePlanBuildsNoResult() {
        #expect(names("SCAN x", "WITH x AS (SELECT * FROM customers x) SELECT * FROM x") == ["unmatched x"])
        #expect(names("SCAN x", "WITH x AS (SELECT * FROM customers) SELECT * FROM x") == ["unmatched x"])
        #expect(names("SCAN main.orders", "WITH orders AS (SELECT * FROM main.orders) SELECT * FROM orders") == ["table orders"])
    }

    @Test func aNameOfWithHoldsOnlyWhereItIsVisible() {
        let statement = "SELECT * FROM orders WHERE id IN (WITH orders AS (SELECT 1) SELECT * FROM orders)"
        #expect(names("SCAN orders", statement) == ["unmatched orders"])
        // Declared after it is read.
        #expect(names("SCAN customers", "WITH a AS (SELECT * FROM products), products AS (SELECT * FROM customers) SELECT * FROM a")
            == ["table customers"])
    }

    /// The view's own `o` is orders; the other one is the subquery. Nothing
    /// tells which line is which.
    @Test func aBuiltResultThatAViewNamesToo() {
        #expect(names("CO-ROUTINE o\n  SCAN customers\nSCAN o\nSCAN o",
                      "SELECT * FROM (SELECT DISTINCT city FROM customers) o JOIN open_orders")
            == ["unmatched customers", "unmatched o", "unmatched o"])
        #expect(names("CO-ROUTINE open_orders\n  SCAN open_orders\nSCAN open_orders", "SELECT * FROM open_orders")
            == ["unmatched open_orders", "unmatched open_orders"])
    }

    // MARK: Speed

    /// The time is printed. The limit only catches work that grows with the
    /// square of the steps.
    @Test func manyStepsAreReadWithoutAWait() {
        let names = (0..<10_000).map { "t\($0)" }
        let lines = names.map { "SEARCH \($0) USING INDEX i (a=?)" }.joined(separator: "\n")
        let statement = "SELECT * FROM " + names.joined(separator: ", ")
        let raw = SQLitePlan.raw(lines)
        let objects = (0..<5000).map { SchemaObject(kind: .table, name: "t\($0)") }
        let clock = ContinuousClock()

        let time = clock.measure {
            _ = PlanReader.read(raw, statement: statement, objects: objects, driver: .sqlite)
        }

        print("10,000 steps of SQLite read in \(time)")
        #expect(time < .seconds(30))
    }
}
