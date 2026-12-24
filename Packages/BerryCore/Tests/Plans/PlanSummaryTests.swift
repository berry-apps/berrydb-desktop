import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Plan summary")
struct PlanSummaryTests {
    private typealias Finding = PlanSummary.Finding

    private func rowByRow(
        _ names: String..., repeats: Bool = false, others: Int = 0, indexes: [String] = []
    ) -> Finding {
        .readsRowByRow(.init(names: names, mayRepeatNames: repeats, othersSearched: others, indexes: indexes))
    }

    private func again(_ table: String, forEachRowOf row: String?) -> Finding {
        .readsAgain(.init(what: .table(table), forEachRowOf: row))
    }

    private func along(_ index: String, of table: String, others: Int = 0, covers: Bool = true) -> Finding {
        .readsAlongIndex(.init(index: index, table: table, others: others, coversTheRead: covers))
    }

    private func finds(_ names: String..., index: PlanIndex? = nil, range: String? = nil) -> Finding {
        .findsRows(.init(names: names, index: index, range: range))
    }

    private func finding(_ lines: String, of statement: String, views: [String: String] = [:]) -> Finding? {
        SQLitePlan.summary(lines, of: statement, views: views)?.finding
    }

    private static let key = "USING INTEGER PRIMARY KEY (rowid=?)"

    // MARK: How a table is read

    @Test func aReadWithoutAnIndexNamesTheTables() {
        #expect(finding("SCAN c", of: "SELECT * FROM customers c LIMIT 5") == rowByRow("customers"))
        let union = "COMPOUND QUERY\n  LEFT-MOST SUBQUERY\n    SCAN a\n  UNION ALL\n    SCAN b\n  UNION ALL\n    SCAN c"
        #expect(finding(union, of: "SELECT * FROM orders a UNION ALL SELECT * FROM products b UNION ALL SELECT * FROM customers c")
            == rowByRow("orders", "products", "customers"))
        // One table under two names.
        #expect(finding(union, of: "SELECT * FROM orders a UNION ALL SELECT * FROM orders b UNION ALL SELECT * FROM orders c")
            == rowByRow("orders"))
        // Not known which table it is, but read without an index.
        #expect(finding("SCAN o\nSEARCH zz \(Self.key)", of: "SELECT * FROM open_orders") == rowByRow("o", repeats: true))
        #expect(finding("SCAN x", of: "WITH x AS (SELECT * FROM customers x) SELECT * FROM x") == rowByRow("x", repeats: true))
    }

    @Test func theOtherTablesAreCountedOnlyWhenAllAreSearched() {
        let statement = "SELECT * FROM orders o JOIN customers c JOIN products p", search = Self.key
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p \(search)", of: statement) == rowByRow("orders", others: 2))
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p USING INDEX i", of: statement) == rowByRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p", of: statement) == rowByRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nJUGGLE p", of: statement) == rowByRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nUSING INDEX i FOR IN-OPERATOR", of: statement) == rowByRow("orders"))
        // The table that is read row by row is searched too.
        #expect(finding("SCAN e\nSEARCH m \(search)", of: "SELECT * FROM employees e JOIN employees m") == rowByRow("employees"))
        // After the filter was filled.
        #expect(finding(
            "SEARCH o USING INDEX i (status=?)\nBLOOM FILTER ON c (id=?)\nSEARCH c \(search)",
            of: "SELECT * FROM orders o JOIN customers c"
        ) == rowByRow("customers", others: 1))
    }

    @Test func aReadAlongAnIndexNamesIt() {
        let statement = "SELECT * FROM orders LIMIT 9"
        #expect(finding("SCAN orders USING COVERING INDEX i", of: statement) == along("i", of: "orders"))
        #expect(finding("SCAN orders USING INDEX i", of: statement) == along("i", of: "orders", covers: false))
        #expect(finding(
            "MERGE (UNION)\n  LEFT\n    SCAN a USING COVERING INDEX i\n  RIGHT\n    SCAN b USING COVERING INDEX j",
            of: "SELECT id FROM orders a UNION SELECT id FROM customers b"
        ) == along("i", of: "orders", others: 1))
        #expect(finding(
            "COMPOUND QUERY\n  LEFT-MOST SUBQUERY\n    SCAN customers\n  UNION USING TEMP B-TREE\n    SCAN products USING COVERING INDEX i",
            of: "SELECT name FROM customers UNION SELECT name FROM products"
        ) == rowByRow("customers", indexes: ["i"]))
    }

    @Test func aTemporaryIndexComesFirst() {
        let statement = "SELECT * FROM orders o JOIN customers c ON c.city = o.status"
        #expect(finding("SCAN o\nBLOOM FILTER ON c (city=?)\nSEARCH c USING AUTOMATIC COVERING INDEX (city=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city"]))
        #expect(finding("SCAN o\nSEARCH c USING AUTOMATIC PARTIAL COVERING INDEX (city=? AND id2=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city", "id2"]))
        // An index begins with the column and SQLite does not take it.
        #expect(finding("SCAN o\nSEARCH c USING AUTOMATIC COVERING INDEX (name=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: []))
        // Part of a column name that holds ` AND `.
        #expect(finding("SEARCH c USING AUTOMATIC COVERING INDEX (a AND b=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: []))
        // No index can be made on a name that is not known, nor on a result.
        #expect(finding("SEARCH zz USING AUTOMATIC COVERING INDEX (city=?)", of: "SELECT * FROM open_orders")
            == .buildsTemporaryIndex(on: "zz", columns: []))
        #expect(finding(
            "MATERIALIZE q\n  SCAN orders\nSCAN c\nSEARCH q USING AUTOMATIC COVERING INDEX (n=?)",
            of: "SELECT * FROM customers c JOIN (SELECT count(*) n FROM orders) q ON q.n = c.id"
        ) == rowByRow("orders", "customers"))
    }

    @Test func aSearchSaysByWhat() {
        let statement = "SELECT * FROM customers WHERE id = 1", index = PlanIndex.named("i", coversTheRead: false)
        #expect(finding("SEARCH customers \(Self.key)", of: statement) == finds("customers", index: .primaryKey))
        #expect(finding("SEARCH customers USING INTEGER PRIMARY KEY (rowid>?)", of: statement)
            == finds("customers", index: .primaryKey, range: "rowid>?"))
        #expect(finding("SEARCH customers USING INDEX i (city=?)", of: statement) == finds("customers", index: index))
        #expect(finding("SEARCH customers USING INDEX i (<expr>=?)", of: statement) == finds("customers", index: index))
        for range in ["<expr>>?", "(a,b)>(?,?)", "a=? AND b<?", "ANY(a) AND b=?"] {
            #expect(finding("SEARCH customers USING INDEX i (\(range))", of: statement)
                == finds("customers", index: index, range: range))
        }
        #expect(finding("SEARCH c \(Self.key)\nSEARCH o USING INDEX i (customer_id=?)",
                        of: "SELECT * FROM customers c JOIN orders o ON o.customer_id = c.id WHERE c.id = 1")
            == finds("customers", "orders"))
        #expect(finding("SCAN CONSTANT ROW\nUSING ROWID SEARCH ON TABLE orders FOR IN-OPERATOR", of: "SELECT 1 IN (SELECT id FROM orders)")
            == finds("orders", index: .primaryKey))
    }

    @Test func whatThePlanLeavesOpenIsNotCalledASearch() {
        let statement = "SELECT max(name) FROM customers"
        #expect(finding("SEARCH customers", of: statement) == .searchesForExtreme(in: "customers"))
        #expect(finding("SEARCH customers USING COVERING INDEX i", of: statement) == .searchesForExtreme(in: "customers"))
        // The value can be one of the other table.
        #expect(finding("SEARCH o USING COVERING INDEX i\nSEARCH c \(Self.key)",
                        of: "SELECT min(c.name) FROM orders o JOIN customers c ON c.id = o.customer_id")
            == .readsUnknownPart(of: "orders"))
        #expect(finding("SEARCH customers USING INDEX i (a=?)\nJUGGLE orders", of: statement) == .unknownStep("JUGGLE orders"))
    }

    @Test func noTableAtAll() {
        #expect(finding("SCAN CONSTANT ROW", of: "SELECT 1") == .readsNoTable)
        #expect(finding("SCAN fts VIRTUAL TABLE INDEX 0:M1", of: "SELECT * FROM fts WHERE fts MATCH 'a'") == .readsNoTable)
        #expect(finding("SCAN 2-ROW VALUES CLAUSE", of: "INSERT INTO customers VALUES (1), (2)") == .readsNoTable)
        #expect(finding(
            "CO-ROUTINE t\n  SETUP\n    SCAN CONSTANT ROW\n  RECURSIVE STEP\n    SCAN t\nSCAN t",
            of: "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t LIMIT 5) SELECT * FROM t"
        ) == .readsNoTable)
    }

    // MARK: How much of it

    @Test(arguments: [
        "SELECT * FROM customers c", "SELECT name, id + 1 AS n FROM customers AS c ORDER BY 2 DESC, name;",
        "EXPLAIN QUERY PLAN SELECT * FROM customers c WHERE city = 'x' AND 3 < c.name", "SELECT * FROM customers c WHERE id = ?1",
        "SELECT * FROM customers c WHERE city IN ('a', :b) AND id BETWEEN -1.5 AND 9 AND id <> 4",
        #"SELECT "c"."name" FROM "customers" "c" WHERE "city" >= $city"#,
    ])
    func aPlainStatementReadsEveryRow(statement: String) {
        #expect(finding("SCAN c", of: statement) == .readsEveryRow(of: "customers"))
        #expect(finding("SCAN c\nUSE TEMP B-TREE FOR ORDER BY", of: statement) == .readsEveryRow(of: "customers"))
        #expect(finding("SCAN c USING COVERING INDEX i", of: statement) == .readsEveryEntry(index: "i", table: "customers"))
        // Another plan than such a statement has.
        #expect(finding("SCAN c EXISTS", of: statement) == rowByRow("customers"))
        #expect(finding("SCAN c\nUSE TEMP B-TREE FOR DISTINCT", of: statement) == rowByRow("customers"))
        #expect(finding("SCAN c USING INDEX i", of: statement) == along("i", of: "customers", covers: false))
    }

    @Test(arguments: [
        "LIMIT 5", "ORDER BY name LIMIT 5", "WHERE 0", "WHERE 5 = 6", "WHERE city IS NULL", "WHERE city = NULL", "GROUP BY city",
        "WHERE city = 'a' AND city = 'b'", "WHERE city = 'a' AND city > 'b'", "WHERE city = 'a' OR id = 1", "WHERE city = city",
        "WHERE nothing = 3", #"WHERE "nothing" = 3"#, "WHERE length(city) = 3", "WHERE city = 3 + 4", "WHERE city LIKE 'a'",
        "WHERE EXISTS (SELECT 1 FROM orders)", "WHERE id IN (SELECT id FROM orders)", "UNION SELECT * FROM customers",
        "WHERE city IN ()", "WHERE NOT city = 'a'", "WHERE c.city = 'a' COLLATE NOCASE", "NOT INDEXED", "WHERE x.city = 'a'",
        "WHERE (city = 'a')", "ORDER BY random()", "; SELECT 1",
    ])
    func anythingElseIsNotSaidToReadEveryRow(rest: String) {
        #expect(finding("SCAN c", of: "SELECT * FROM customers c \(rest)") == rowByRow("customers"))
    }

    @Test func aListThatCanEndTheReadIsNotPlain() {
        for list in ["DISTINCT city", "count(*)", "max(city)", "(SELECT 1)", "city, (id)", "count(*) FILTER (WHERE id = 1)"] {
            #expect(finding("SCAN c", of: "SELECT \(list) FROM customers c") == rowByRow("customers"), "\(list)")
        }
    }

    /// A name in the condition could be no column at all.
    @Test func withoutTheColumnsNoConditionIsTrusted() {
        let reading = PlanReader.read(
            SQLitePlan.raw("SCAN customers"), statement: "SELECT * FROM customers WHERE city = 'x'",
            objects: SQLitePlan.objects, driver: .sqlite
        )
        guard case .plan(_, let summary) = reading else {
            Issue.record("not read")
            return
        }
        #expect(summary.finding == rowByRow("customers"))
        #expect(summary.advice == nil)
    }

    @Test func aReadInsideAnotherIsSaidToStartOver() {
        let join = "SELECT * FROM customers c JOIN orders o ON o.total < c.id"
        #expect(finding("SCAN c\nSCAN o", of: join) == again("orders", forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o LEFT-JOIN", of: join.replacingOccurrences(of: "JOIN", with: "LEFT JOIN"))
            == again("orders", forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o USING COVERING INDEX i", of: join)
            == .readsAgain(.init(what: .index("i"), forEachRowOf: "customers")))
        #expect(finding("SCAN c\nSCAN o\nUSE TEMP B-TREE FOR ORDER BY", of: join + " ORDER BY total")
            == again("orders", forEachRowOf: "customers"))
        // The innermost one, with more than one loop around it.
        #expect(finding("SCAN c\nSCAN o\nSCAN p", of: "SELECT * FROM customers c, orders o, products p")
            == again("products", forEachRowOf: nil))
        let three = join + " JOIN products p ON p.id = c.id"
        #expect(finding("SCAN c\nSEARCH p \(Self.key)\nSCAN o", of: three) == again("orders", forEachRowOf: nil))
        // An empty table of products would end the read of orders.
        #expect(finding("SCAN c\nSCAN o\nSEARCH p \(Self.key)", of: three) == rowByRow("customers", "orders", others: 1))
    }

    @Test func aReadThatMayNotStartOverIsNotSaidTo() {
        let join = "SELECT * FROM customers c JOIN orders o ON o.total < c.id"
        for (plan, statement) in [
            ("SCAN c\nSCAN o", join + " LIMIT 3"), ("SCAN c\nSCAN o EXISTS", join),
            ("SCAN c\nSCAN o", join + " AND 5 = 6"), ("SCAN c\nSCAN o", "SELECT * FROM customers c LEFT JOIN orders o ON c.id = 5"),
            ("SCAN c\nSCAN o", "SELECT * FROM customers c JOIN orders o USING (id)"),
        ] {
            #expect(finding(plan, of: statement) == rowByRow("customers", "orders"), "\(statement)")
        }
        // At most one row comes before it.
        #expect(finding("SEARCH c \(Self.key)\nSCAN o", of: join + " WHERE c.id = 5") == rowByRow("orders", others: 1))
    }

    @Test func aTotalInTheListOfColumnsStartsOver() {
        let plan = "SCAN c\nCORRELATED SCALAR SUBQUERY 1\n  SCAN o"
        func finding(_ list: String, _ rest: String = "", _ plan: String = plan) -> Finding? {
            self.finding(plan, of: "SELECT \(list) FROM customers c \(rest)")
        }
        #expect(finding("name, (SELECT sum(total) FROM orders o WHERE o.total = c.id) n") == again("orders", forEachRowOf: "customers"))
        let weak = rowByRow("customers", "orders")
        #expect(finding("(SELECT total FROM orders o WHERE o.total = c.id)") == weak)
        #expect(finding("(SELECT max(total) FROM orders o WHERE o.total = c.id)") == weak)
        #expect(finding("(SELECT sum(total) FROM orders o WHERE c.id = 3)") == weak)
        #expect(finding("(SELECT sum(total) FROM orders o)") == weak)
        #expect(finding("id = 1 AND (SELECT sum(total) FROM orders o WHERE o.total = c.id)") == weak)
        #expect(finding("(SELECT sum(total) FROM orders o WHERE o.total = c.id)", "LIMIT 1") == weak)
        #expect(finding("(SELECT sum(total) FROM orders o WHERE o.total = c.id)", "", "SCAN c\nSCALAR SUBQUERY 1\n  SCAN o") == weak)
    }

    // MARK: What is said with every finding

    @Test func theNoteAboutTriggersComesWithEveryWrite() {
        let plans = [
            "SCAN customers", "SCAN customers USING COVERING INDEX i", "SEARCH customers", "JUGGLE customers",
            "SEARCH customers USING AUTOMATIC COVERING INDEX (city=?)", "SEARCH customers USING INDEX i (city=?)",
            "SCAN customers\nSCAN orders", "SCAN 2-ROW VALUES CLAUSE",
        ]
        for plan in plans {
            #expect(SQLitePlan.summary(plan, of: "UPDATE customers SET city = 'x'")?.hidesTriggers == true, "\(plan)")
            #expect(SQLitePlan.summary(plan, of: "SELECT * FROM customers, orders")?.hidesTriggers == false, "\(plan)")
        }
    }

    @Test func aNameThatIsNotMatchedIsSaidWithEveryFinding() {
        for plan in ["SCAN o", "SCAN o USING COVERING INDEX i", "SEARCH o", "SEARCH o USING INDEX i (a=?)"] {
            let summary = SQLitePlan.summary("\(plan)\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)", of: "SELECT * FROM open_orders")
            #expect(summary?.unmatched == ["o", "zz"], "\(plan)")
        }
        // `o` could be the table that the other step reads.
        #expect(finding("SCAN o USING COVERING INDEX i\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)", of: "SELECT * FROM open_orders")
            == along("i", of: "o"))
    }

    @Test func theRowsOfAFunctionNeedNoName() {
        let summary = SQLitePlan.summary("SCAN j VIRTUAL TABLE INDEX 1:\nSCAN c", of: "SELECT * FROM json_each('[]') j, customers c")
        #expect(summary?.finding == rowByRow("customers"))
        #expect(summary?.unmatched == [])
    }

    // MARK: Advice

    private func advice(_ condition: String, _ lines: String = "SCAN c") -> String? {
        SQLitePlan.summary(lines, of: "SELECT * FROM customers c \(condition)")?.advice?.column
    }

    @Test(arguments: [
        "WHERE city = 'x'", "WHERE c.city = :city", "WHERE 'x' < city", "WHERE city IN ('x', 'y')", "WHERE city BETWEEN 'a' AND 'b'",
        #"WHERE "city" >= 'x'"#, "WHERE city = 'x' ORDER BY name LIMIT 3", "WHERE city > 'x' ORDER BY city DESC, name",
        "WHERE id > 3 AND city = 'x'", "WHERE name LIKE '%a' AND city = 'x' GROUP BY city",
        "WHERE name = 'x' AND id > 3 AND city > 'y'", "WHERE (name = 'a' OR name = 'b') AND city = ?",
    ])
    func anIndexIsSuggestedOnTheColumnThatIsCompared(condition: String) {
        #expect(advice(condition) == "city")
    }

    @Test(arguments: [
        "", "ORDER BY city", "WHERE 1", "WHERE city LIKE '%x%'", "WHERE lower(city) = 'x'", "WHERE city <> 'x'",
        "WHERE city IS NOT NULL", "WHERE city NOT IN ('x')", "WHERE NOT city = 'x'", "WHERE city = 'x' OR name = 'y'",
        "WHERE city = name", "WHERE city = lower('X')", "WHERE city = 'x' COLLATE NOCASE", "WHERE +city = 'x'",
        "WHERE EXISTS (SELECT 1 FROM orders WHERE city = 'x')", "UNION SELECT * FROM products WHERE city = 3",
        "GROUP BY city HAVING city = 'x'", "WHERE nothing = 3", #"WHERE "nothing" = 3"#, "NOT INDEXED WHERE city = 'x'",
        "WHERE CASE WHEN id = 1 THEN name = 'b' AND city = 'x' ELSE 0 END", "WHERE name BETWEEN lower('A') AND city = 'x'",
        // SQLite can take the table as it is, which has this order.
        "WHERE city = 'x' AND 0", "WHERE city = 'x' AND FALSE", "WHERE city = 'x' AND (0)", "WHERE city = 'x' AND abs(0)",
        "WHERE (name = 'b' AND 0) AND city = 'x'", "WHERE city > 'x' ORDER BY id DESC", "WHERE city IN ('x', 'y') GROUP BY id",
        // An index begins with these.
        "WHERE name = 'x'", "WHERE id = 3",
    ])
    func noIndexIsSuggestedWhereItWouldNotHelp(condition: String) {
        #expect(advice(condition) == nil)
    }

    /// An index answers a range and gives an order only when both are of the
    /// same column.
    @Test(arguments: [
        ("SELECT a.x FROM t a WHERE a.x > 3 ORDER BY a.x", true), ("SELECT x FROM t a WHERE a.x > 3 ORDER BY x", true),
        ("SELECT DISTINCT x FROM t WHERE x > 3 ORDER BY x", false),
        ("SELECT a.x FROM t a JOIN t b ON b.x = a.y WHERE a.x > 3 ORDER BY b.x", false),
        ("SELECT y AS x FROM t WHERE x > 3 ORDER BY x", false), ("SELECT y x FROM t WHERE x > 3 ORDER BY x", false),
        ("SELECT max(y) x FROM t WHERE x > 3 GROUP BY x", false),
    ])
    func anIndexForARangeAlsoGivesTheOrder(statement: String, isSuggested: Bool) {
        #expect(PlainSelect.conditionsForAnIndex(of: statement, driver: .sqlite).isEmpty == !isSuggested)
    }

    @Test func noIndexIsSuggestedWhenAnotherReadIsMeant() {
        #expect(advice("JOIN orders o WHERE city = 'x'", "SCAN c\nSCAN o") == nil)
        #expect(advice("JOIN orders o WHERE city = 'x'", "SCAN o\nSEARCH c \(Self.key)") == nil)
        #expect(advice("JOIN orders o WHERE city = 'x'", "SCAN c\nSEARCH o \(Self.key)") == "city")
        #expect(advice("WHERE city = 'x'", "SCAN c USING INDEX i") == nil)
    }

    // MARK: Plans of the SQLite of this Mac

    /// What the summary says for `statement` on a database with views, an
    /// index and a full-text table. Only claims every supported version of
    /// SQLite gives the same plan for are compared. `temporary` is the
    /// statement that makes an object of this session only.
    private func summary(of statement: String, with temporary: String? = nil) async throws -> PlanSummary? {
        let path = NSTemporaryDirectory() + "berry-plan-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try await SQLiteDriver().connect(.sqlite(path: path))
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, city TEXT)",
            #"CREATE TABLE "order items" (id INTEGER PRIMARY KEY, customer INT, "a b" INT)"#,
            #"CREATE INDEX "ix a b" ON "order items" ("a b")"#,
            "CREATE TABLE reviews (id INTEGER PRIMARY KEY, customer INT, rating INT)",
            #"CREATE VIEW vv AS SELECT o.id, zz.name FROM "order items" o JOIN customers zz ON zz.id = o.customer"#,
            // The name of another table as an alias.
            "CREATE VIEW misnamed AS SELECT reviews.city FROM customers reviews",
            "CREATE VIEW outer_view AS SELECT * FROM misnamed",
            "CREATE VIRTUAL TABLE fts USING fts5(body)",
        ] + [temporary].compactMap(\.self) {
            for try await _ in connection.execute(sql) {}
        }
        var columns: [ColumnMeta] = [], rows: [[BerryValue]] = []
        for try await event in connection.execute("EXPLAIN QUERY PLAN " + statement) {
            switch event {
            case .columns(let metas): columns = metas
            case .rows(let batch): rows += batch
            case .complete: break
            }
        }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: .sqlite(path: path), connection: connection,
            capabilities: Capabilities(explain: true), dialect: SQLiteDialect(), driverDisplayName: "SQLite",
            tunnel: nil, recordHistory: false
        )
        let objects = ["customers", "order items", "reviews", "fts"].map { SchemaObject(kind: .table, name: $0) }
            + ["vv", "misnamed", "outer_view"].map { SchemaObject(kind: .view, name: $0) }
        let schema = await PlanReader.schema(for: statement, objects: objects, on: session)
        await connection.close()
        let raw = RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows)
        guard case .plan(_, let summary) = PlanReader.read(
            raw, statement: statement, objects: objects, schema: schema, driver: .sqlite
        ) else { return nil }
        return summary
    }

    @Test func realPlans() async throws {
        func finding(_ statement: String) async throws -> Finding? { try await summary(of: statement)?.finding }

        #expect(try await finding("SELECT * FROM customers c WHERE city = 'x'") == .readsEveryRow(of: "customers"))
        #expect(try await finding("SELECT * FROM main.customers") == rowByRow("customers"))
        #expect(try await finding("SELECT * FROM customers WHERE id = 3") == finds("customers", index: .primaryKey))
        #expect(try await finding("SELECT * FROM customers WHERE id > 3") == finds("customers", index: .primaryKey, range: "rowid>?"))
        #expect(try await finding(#"SELECT * FROM "order items" WHERE "a b" = 1"#)
            == finds("order items", index: .named("ix a b", coversTheRead: false)))
        #expect(try await finding("SELECT max(name) FROM customers") == .searchesForExtreme(in: "customers"))
        #expect(try await finding("SELECT * FROM fts WHERE fts MATCH 'a'") == .readsNoTable)
        #expect(try await finding("SELECT 1") == .readsNoTable)
        #expect(try await finding("INSERT INTO customers VALUES (1, 'a', 'b')") == nil)
        #expect(try await finding("SELECT * FROM customers LIMIT 5") == rowByRow("customers"))
        #expect(try await finding("SELECT * FROM customers a LEFT JOIN reviews b ON b.rating < a.id")
            == again("reviews", forEachRowOf: "customers"))
        #expect(try await finding("SELECT *, (SELECT sum(rating) FROM reviews r WHERE r.customer = c.id) FROM customers c")
            == again("reviews", forEachRowOf: "customers"))
        #expect(try await summary(of: "SELECT * FROM customers WHERE city = 'x'")?.advice == .init(table: "customers", column: "city"))
        #expect(try await summary(of: #"SELECT * FROM "order items" WHERE "a b" + 0 = 1 AND "a b" > 1 AND id > 0"#)?.advice == nil)
    }

    /// A temporary view or table comes before one of the database with the
    /// same name, and no list of tables shows it.
    @Test func aNameThatATemporaryViewHidesIsNotSaidToBeReadWhole() async throws {
        let statement = "SELECT * FROM customers"
        #expect(try await summary(of: statement)?.finding == .readsEveryRow(of: "customers"))
        for view in [
            "SELECT * FROM main.customers LIMIT 3", "SELECT * FROM reviews AS customers LIMIT 3",
            "SELECT * FROM main.customers WHERE id < 0 AND 0",
        ] {
            let hidden = try await summary(of: statement, with: "CREATE TEMP VIEW Customers AS \(view)")
            // SQLite 3.54.0 writes `main.customers` into such a plan.
            let name = try #require(hidden?.unmatched.first)
            #expect(["customers", "main.customers"].contains(name))
            #expect(hidden?.finding == rowByRow(name, repeats: true), "\(view)")
            #expect(hidden?.advice == nil)
            #expect(hidden?.temporaryNamesakes == ["customers"])
        }
        let other = try await summary(of: statement, with: "CREATE TEMP VIEW other AS SELECT 1")
        #expect(other?.temporaryNamesakes == [])
        #expect(other?.finding == .readsEveryRow(of: "customers"))
    }

    @Test func realPlansOfViews() async throws {
        let view = try await summary(of: "SELECT * FROM vv")
        #expect(view?.finding == rowByRow("order items", others: 1))
        #expect(view?.unmatched == [])
        #expect(try await summary(of: "SELECT * FROM misnamed")?.finding == rowByRow("customers"))
        #expect(try await summary(of: "SELECT * FROM outer_view")?.finding == rowByRow("customers"))
        #expect(try await summary(of: "SELECT * FROM sqlite_schema")?.finding == .readsEveryRow(of: "sqlite_schema"))
        #expect(try await summary(of: "SELECT * FROM sqlite_schema")?.unmatched == [])
        let rows = try await summary(of: "SELECT * FROM json_each('[1]') j")
        #expect(rows?.finding == .readsNoTable && rows?.unmatched == [])
    }
}
