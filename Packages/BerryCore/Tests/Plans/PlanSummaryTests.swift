import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Plan summary")
struct PlanSummaryTests {
    private typealias Finding = PlanSummary.Finding

    private func everyRow(
        _ names: String..., repeats: Bool = false, early: Bool = false, others: Int = 0, indexes: [String] = []
    ) -> Finding {
        .readsEveryRow(.init(
            names: names, mayRepeatNames: repeats, mayStopEarly: early, othersSearched: others, wholeIndexes: indexes
        ))
    }

    private func again(
        _ what: PlanSummary.ReadAgain.What, forEachRowOf row: String?, early: Bool = false
    ) -> Finding {
        .readsAgain(.init(what: what, forEachRowOf: row, mayStopEarly: early))
    }

    private func index(
        _ index: String, on table: String, others: Int = 0, _ read: PlanSummary.TableRead = .none, early: Bool = false
    ) -> Finding {
        .readsWholeIndex(.init(index: index, table: table, others: others, tableRead: read, mayStopEarly: early))
    }

    private func searched(range: Bool = false, virtual: Bool = false) -> Finding {
        .searchesEveryTable(.init(hasRange: range, hasVirtualTable: virtual))
    }

    private func finding(_ lines: String, of statement: String, views: [String: String] = [:]) -> Finding? {
        SQLitePlan.summary(lines, of: statement, views: views)?.finding
    }

    @Test func aFullReadNamesTheTable() {
        #expect(finding("SCAN c", of: "SELECT * FROM customers c") == everyRow("customers"))
        let union = "COMPOUND QUERY\n  LEFT-MOST SUBQUERY\n    SCAN a\n  UNION ALL\n    SCAN b\n  UNION ALL\n    SCAN c"
        #expect(finding(union, of: "SELECT * FROM orders a UNION ALL SELECT * FROM products b UNION ALL SELECT * FROM customers c")
            == everyRow("orders", "products", "customers"))
        // One table under two names.
        #expect(finding(union, of: "SELECT * FROM orders a UNION ALL SELECT * FROM orders b UNION ALL SELECT * FROM orders c")
            == everyRow("orders"))
    }

    @Test func theOtherTablesAreCountedOnlyWhenAllAreSearched() {
        let statement = "SELECT * FROM orders o JOIN customers c JOIN products p"
        let search = "USING INTEGER PRIMARY KEY (rowid=?)"
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p \(search)", of: statement)
            == everyRow("orders", others: 2))
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p USING INDEX i", of: statement) == everyRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nSEARCH p", of: statement) == everyRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nJUGGLE p", of: statement) == everyRow("orders"))
        #expect(finding("SCAN o\nSEARCH c \(search)\nUSING INDEX i FOR IN-OPERATOR", of: statement) == everyRow("orders"))
        // The table that is read in full is searched too.
        #expect(finding("SCAN e\nSEARCH m \(search)", of: "SELECT * FROM employees e JOIN employees m")
            == everyRow("employees"))
    }

    /// The plan is the same with and without LIMIT.
    @Test func aReadThatCanEndEarlyIsNotSaidToBeWhole() {
        #expect(finding("SCAN customers", of: "SELECT * FROM customers LIMIT 3") == everyRow("customers", early: true))
        #expect(finding("SCAN customers EXISTS", of: "SELECT 1 WHERE EXISTS (SELECT 1 FROM customers)")
            == everyRow("customers", early: true))
        #expect(finding("SCAN CONSTANT ROW\nSCALAR SUBQUERY 1\n  SCAN customers", of: "SELECT (SELECT id FROM customers)")
            == everyRow("customers", early: true))
    }

    @Test func rowsThatAreSortedOrGroupedAreAllRead() {
        for step in ["ORDER BY", "GROUP BY"] {
            #expect(finding("SCAN customers\nUSE TEMP B-TREE FOR \(step)", of: "SELECT * FROM customers ORDER BY name LIMIT 5")
                == everyRow("customers"))
            // The LIMIT belongs to the query below, which is read first.
            #expect(finding(
                "CO-ROUTINE q\n  SCAN customers\nSCAN q\nUSE TEMP B-TREE FOR \(step)",
                of: "SELECT * FROM (SELECT * FROM customers LIMIT 5) q ORDER BY name"
            ) == everyRow("customers", early: true))
        }
        // Part of the order comes from an index, so groups of rows are sorted
        // one after the other.
        for step in ["LAST TERM OF ORDER BY", "LAST 2 TERMS OF ORDER BY", "DISTINCT"] {
            #expect(finding("SCAN customers\nUSE TEMP B-TREE FOR \(step)", of: "SELECT * FROM customers ORDER BY city, name LIMIT 5")
                == everyRow("customers", early: true))
        }
    }

    @Test func whyAReadMayEndEarlyIsSaid() {
        func reason(_ statement: String, _ views: [String: String] = [:]) -> PlanSummary.EarlyEnd? {
            SQLitePlan.summary("SCAN o", of: statement, views: views)?.earlyEnd
        }
        #expect(reason("SELECT * FROM orders o") == nil)
        #expect(reason("SELECT * FROM orders o LIMIT 5") == .limit)
        #expect(reason("SELECT * FROM open_orders") == .other)
        #expect(reason("SELECT * FROM open_orders", ["open_orders": "CREATE VIEW open_orders AS SELECT * FROM orders o"]) == nil)
        #expect(reason("SELECT * FROM open_orders", ["open_orders": "CREATE VIEW open_orders AS SELECT * FROM orders o LIMIT 9"])
            == .limit)
        #expect(SQLitePlan.summary("SCAN CONSTANT ROW\nSCALAR SUBQUERY 1\n  SCAN orders", of: "SELECT (SELECT sum(total) FROM orders)")?
            .earlyEnd == .other)
    }

    // MARK: Read again

    @Test func aFullReadInsideAnotherIsSaidToStartOver() {
        let join = "SELECT * FROM customers c JOIN orders o ON o.total < c.id"
        #expect(finding("SCAN c\nSCAN o", of: join) == again(.tables(["orders"]), forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o USING COVERING INDEX i", of: join) == again(.index("i"), forEachRowOf: "customers"))
        #expect(finding("SCAN c USING INDEX n\nSCAN o LEFT-JOIN", of: join) == again(.tables(["orders"]), forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o EXISTS", of: join) == again(.tables(["orders"]), forEachRowOf: "customers", early: true))
        #expect(finding("SCAN c\nSCAN o\nSCAN p", of: "SELECT * FROM customers c, orders o, products p")
            == again(.tables(["orders", "products"]), forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o\nUSE TEMP B-TREE FOR ORDER BY", of: join + " ORDER BY 1 LIMIT 3")
            == again(.tables(["orders"]), forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCAN o", of: join + " LIMIT 3") == again(.tables(["orders"]), forEachRowOf: "customers", early: true))
    }

    @Test func aCorrelatedSubqueryStartsOver() {
        let statement = "SELECT name, (SELECT sum(total) FROM orders o WHERE o.total = c.id) FROM customers c"
        #expect(finding("SCAN c\nCORRELATED SCALAR SUBQUERY 1\n  SCAN o", of: statement)
            == again(.tables(["orders"]), forEachRowOf: "customers", early: true))
        #expect(finding("SCAN c\nCORRELATED LIST SUBQUERY 1\n  SCAN o", of: statement)
            == again(.tables(["orders"]), forEachRowOf: "customers"))
        #expect(finding("SCAN c\nSCALAR SUBQUERY 1\n  SCAN o", of: statement) == everyRow("customers", "orders", early: true))
        // Through a result that the subquery builds.
        #expect(finding("SCAN c\nCORRELATED LIST SUBQUERY 2\n  CO-ROUTINE q\n    SCAN o\n  SCAN q", of:
            "SELECT * FROM customers c WHERE id IN (SELECT n FROM (SELECT DISTINCT total n FROM orders o WHERE id > c.id) q)")
            == again(.tables(["orders"]), forEachRowOf: "customers"))
    }

    /// The inner one can depend on the outermost query only, so it is not
    /// said which rows start it over.
    @Test func aSubqueryInsideASubqueryNamesNoTable() {
        #expect(finding(
            "SCAN c\nCORRELATED LIST SUBQUERY 2\n  SEARCH p USING INTEGER PRIMARY KEY (rowid=?)\n  CORRELATED LIST SUBQUERY 1\n    SCAN o",
            of: "SELECT * FROM customers c WHERE id IN (SELECT id FROM products p WHERE id = c.id AND id IN (SELECT id FROM orders o WHERE total = c.id))"
        ) == again(.tables(["orders"]), forEachRowOf: "customers"))
        #expect(finding(
            "SCAN c\nCORRELATED LIST SUBQUERY 2\n  SCAN p\n  CORRELATED LIST SUBQUERY 1\n    SCAN o",
            of: "SELECT * FROM customers c WHERE id IN (SELECT id FROM products p WHERE x = c.id AND id IN (SELECT id FROM orders o WHERE total = c.id))"
        ) == again(.tables(["products", "orders"]), forEachRowOf: nil))
    }

    /// A key finds one row at most, and nothing tells how many rows a built
    /// result or a virtual table has.
    @Test func aReadThatMayHappenOnceIsNotSaidToStartOver() {
        let statement = "SELECT * FROM customers c, orders o WHERE c.id = 5"
        let key = "SEARCH c USING INTEGER PRIMARY KEY (rowid=?)"
        #expect(finding("\(key)\nSCAN o", of: statement) == everyRow("orders", others: 1))
        #expect(finding("\(key)\nSCAN o\nCORRELATED LIST SUBQUERY 1\n  SCAN p", of:
            "SELECT * FROM customers c, orders o WHERE c.id = 5 AND o.id IN (SELECT id FROM products p WHERE x = c.id)")
            == everyRow("orders", "products", others: 1))
        #expect(finding("MATERIALIZE q\n  SCAN orders\nSCAN q\nSCAN c", of: "SELECT * FROM (SELECT count(*) FROM orders) q, customers c")
            == everyRow("orders", "customers"))
        #expect(finding("SCAN j VIRTUAL TABLE INDEX 1:\nSCAN c", of: "SELECT * FROM json_each('[]') j, customers c")
            == everyRow("customers"))
        #expect(finding("SCAN c\nMATERIALIZE q\n  SCAN orders\nSCAN q", of: "SELECT * FROM customers c, (SELECT count(*) FROM orders) q")
            == everyRow("customers", "orders"))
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
            == index("i", on: "o", .elsewhere, early: true))
    }

    // MARK: Advice

    private func advice(_ lines: String, of statement: String) -> PlanSummary.Advice? {
        SQLitePlan.summary(lines, of: statement)?.advice
    }

    @Test(arguments: [
        "city = 'x'", "c.city = 'x'", "(city = 'x' AND name > 'a')", "city IN ('x', 'y')", "city BETWEEN 'a' AND 'b'",
        "city IS NULL", #""city" >= 'x'"#, "city = 'x' ORDER BY name",
    ])
    func aFullReadOfOneTableWithAConditionCanBeAvoided(condition: String) {
        #expect(advice("SCAN c", of: "SELECT * FROM customers c WHERE \(condition)") == .indexForCondition)
    }

    @Test(arguments: [
        "SELECT * FROM customers c", "SELECT * FROM customers c ORDER BY city", "SELECT * FROM customers c WHERE 1",
        "SELECT * FROM customers c WHERE city LIKE '%x%'", "SELECT * FROM customers c WHERE lower(city) = 'x'",
        "SELECT * FROM customers c WHERE city <> 'x'", "SELECT * FROM customers c WHERE city != 'x'",
        "SELECT * FROM customers c WHERE city IS NOT NULL", "SELECT * FROM customers c WHERE city NOT IN ('x')",
        "SELECT * FROM customers c WHERE EXISTS (SELECT 1 FROM orders WHERE customer_id = c.id)",
        "SELECT * FROM customers c UNION SELECT * FROM products WHERE id = 3", "SELECT * FROM customers c GROUP BY city HAVING count(*) = 2",
        "INSERT INTO orders (id) SELECT id FROM customers c WHERE true ON CONFLICT DO UPDATE SET id = 3 WHERE id = 4",
        // One of the two is read in full whatever index there is.
        "SELECT * FROM customers c JOIN orders o ON o.customer_id = c.id WHERE o.id = 3",
    ])
    func noAdviceWhereAnIndexWouldNotHelp(statement: String) {
        #expect(advice("SCAN c", of: statement) == nil)
    }

    @Test func aRepeatedReadCanBeAvoidedByAnIndexOnWhatIsCompared() {
        let plan = "SCAN c\nSCAN o"
        #expect(advice(plan, of: "SELECT * FROM customers c JOIN orders o ON o.total < c.id") == .indexForRepeatedTable("orders"))
        #expect(advice(plan, of: "SELECT * FROM customers c, orders o WHERE o.total < c.id") == .indexForRepeatedTable("orders"))
        #expect(advice(plan, of: "SELECT * FROM customers c, orders o") == nil)
        #expect(advice(plan, of: "SELECT * FROM customers c, orders o WHERE c.id < 5") == nil)
        #expect(advice("SCAN c\nCORRELATED SCALAR SUBQUERY 1\n  SCAN o",
                       of: "SELECT (SELECT sum(total) FROM orders o WHERE o.total = c.id) FROM customers c")
            == .indexForRepeatedTable("orders"))
    }

    @Test func aNameThatIsNotMatchedIsStillReadInFull() {
        #expect(finding("SCAN o\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)", of: "SELECT * FROM open_orders")
            == everyRow("o", repeats: true, early: true))
    }

    @Test func aTableThatIsReadThroughAnIndexBesidesIsNotLeftOut() {
        #expect(finding(
            "COMPOUND QUERY\n  LEFT-MOST SUBQUERY\n    SCAN customers\n  UNION USING TEMP B-TREE\n    SCAN products USING COVERING INDEX i",
            of: "SELECT name FROM customers UNION SELECT name FROM products"
        ) == everyRow("customers", indexes: ["i"]))
    }

    /// The table is searched by index as well, after the filter was filled.
    @Test func aBloomFilterReadsItsTable() {
        #expect(finding(
            "SEARCH o USING INDEX i (status=?)\nBLOOM FILTER ON c (id=?)\nSEARCH c USING INTEGER PRIMARY KEY (rowid=?)",
            of: "SELECT * FROM orders o JOIN customers c"
        ) == everyRow("customers", others: 1))
    }

    @Test func aWholeIndexIsNotEveryRow() {
        let statement = "SELECT * FROM orders"
        #expect(finding("SCAN orders USING COVERING INDEX i", of: statement)
            == index("i", on: "orders"))
        #expect(finding("SCAN orders USING INDEX i", of: statement)
            == index("i", on: "orders", .throughIndex))
        #expect(finding("SCAN a USING COVERING INDEX i\nSEARCH b USING INDEX j (x=?)", of: "SELECT * FROM orders a, orders b")
            == index("i", on: "orders", .elsewhere))
        #expect(finding(
            "MERGE (UNION)\n  LEFT\n    SCAN a USING COVERING INDEX i\n  RIGHT\n    SCAN b USING COVERING INDEX j",
            of: "SELECT id FROM orders a UNION SELECT id FROM customers b LIMIT 1"
        ) == index("i", on: "orders", others: 1, early: true))
        // The table is opened as well, to change its rows.
        #expect(finding("SCAN orders USING COVERING INDEX i", of: "UPDATE orders SET total = 1") == index("i", on: "orders", .elsewhere))
    }

    @Test func aTemporaryIndexComesFirst() {
        let statement = "SELECT * FROM orders o JOIN customers c ON c.city = o.status"
        #expect(finding("SCAN o\nBLOOM FILTER ON c (city=?)\nSEARCH c USING AUTOMATIC COVERING INDEX (city=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city"]))
        #expect(finding("SCAN o\nSEARCH c USING AUTOMATIC PARTIAL COVERING INDEX (city=? AND name=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city", "name"]))
        // Part of a column name that holds ` AND `.
        #expect(finding("SEARCH c USING AUTOMATIC COVERING INDEX (a AND b=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: []))
        // No index can be made on a name that is not known, nor on a result.
        #expect(finding("SEARCH zz USING AUTOMATIC COVERING INDEX (city=?)", of: "SELECT * FROM open_orders")
            == .buildsTemporaryIndex(on: "zz", columns: []))
        #expect(finding(
            "MATERIALIZE q\n  SCAN orders\nSCAN c\nSEARCH q USING AUTOMATIC COVERING INDEX (n=?)",
            of: "SELECT * FROM customers c JOIN (SELECT count(*) n FROM orders) q ON q.n = c.id"
        ) == everyRow("orders", "customers"))
    }

    @Test func searchesAreSaidToBeSearches() {
        let statement = "SELECT * FROM customers WHERE id = 1"
        #expect(finding("SEARCH customers USING INTEGER PRIMARY KEY (rowid=?)", of: statement) == searched())
        #expect(finding("SEARCH customers USING INTEGER PRIMARY KEY (rowid>?)", of: statement) == searched(range: true))
        #expect(finding("SEARCH customers USING INDEX i (ANY(a) AND b=?)", of: statement) == searched(range: true))
        #expect(finding("SEARCH customers USING INDEX i (city=?)", of: "UPDATE customers SET name = '' WHERE city = 'x'")
            == searched())
        #expect(finding("SEARCH c EXISTS USING COVERING INDEX i (city=?)", of: "SELECT 1 WHERE EXISTS (SELECT 1 FROM customers c)")
            == searched())
        #expect(finding("SEARCH customers USING INDEX i (<expr>=?)", of: statement) == searched())
        for range in ["<expr>>?", "(a,b)>(?,?)", "a=? AND b<?"] {
            #expect(finding("SEARCH customers USING INDEX i (\(range))", of: statement) == searched(range: true))
        }
        #expect(finding("SEARCH customers USING INDEX i (city=?)\nSCAN j VIRTUAL TABLE INDEX 1:", of: "SELECT * FROM customers, json_each('[]') j")
            == searched(virtual: true))
    }

    /// Never "No table is read in full".
    @Test func whatIsNotCertainIsNotCalledSearched() {
        let statement = "SELECT max(name) FROM customers"
        #expect(finding("SEARCH customers", of: statement) == .searchesForExtreme(in: "customers"))
        #expect(finding("SEARCH customers USING COVERING INDEX i", of: statement) == .searchesForExtreme(in: "customers"))
        // The value can be one of the other table.
        #expect(finding("SEARCH o USING COVERING INDEX i\nSEARCH c USING INTEGER PRIMARY KEY (rowid=?)",
                        of: "SELECT min(c.name) FROM orders o JOIN customers c ON c.id = o.customer_id")
            == .readsUnknownPart(of: "orders"))
        #expect(finding("SEARCH customers USING INDEX i (a=?)\nJUGGLE orders", of: statement) == .unknownStep("JUGGLE orders"))
        #expect(finding("SCAN x", of: "WITH x AS (SELECT * FROM customers x) SELECT * FROM x")
            == everyRow("x", repeats: true))
    }

    @Test func noTableAtAll() {
        #expect(finding("SCAN CONSTANT ROW", of: "SELECT 1") == .readsNoTable)
        #expect(finding("SCAN fts VIRTUAL TABLE INDEX 0:M1", of: "SELECT * FROM fts WHERE fts MATCH 'a'")
            == .readsNoTable)
        #expect(finding("SCAN 2-ROW VALUES CLAUSE", of: "INSERT INTO customers VALUES (1), (2)")
            == .readsNoTable)
        #expect(finding("SCAN CONSTANT ROW\nUSING ROWID SEARCH ON TABLE orders FOR IN-OPERATOR", of: "SELECT 1 IN (SELECT id FROM orders)")
            == searched())
        #expect(finding(
            "CO-ROUTINE t\n  SETUP\n    SCAN CONSTANT ROW\n  RECURSIVE STEP\n    SCAN t\nSCAN t",
            of: "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t LIMIT 5) SELECT * FROM t"
        ) == .readsNoTable)
    }

    // MARK: Plans of the SQLite of this Mac

    /// What the summary says for `statement` on a database with views, an
    /// index and a full-text table. Only claims every supported version of
    /// SQLite gives the same plan for are compared.
    private func summary(of statement: String) async throws -> PlanSummary? {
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
        ] {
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
        let views = await PlanReader.viewDefinitions(for: statement, objects: objects, on: session)
        await connection.close()
        let raw = RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows)
        guard case .plan(_, let summary) = PlanReader.read(
            raw, statement: statement, objects: objects, viewDefinitions: views, driver: .sqlite
        ) else { return nil }
        return summary
    }

    @Test func realPlans() async throws {
        func finding(_ statement: String) async throws -> Finding? { try await summary(of: statement)?.finding }

        #expect(try await finding("SELECT * FROM customers c WHERE city = 'x'") == everyRow("customers"))
        #expect(try await finding("SELECT * FROM main.customers") == everyRow("customers"))
        #expect(try await finding("SELECT * FROM customers WHERE id = 3") == searched())
        #expect(try await finding("SELECT * FROM customers WHERE id > 3") == searched(range: true))
        #expect(try await finding(#"SELECT * FROM "order items" WHERE "a b" = 1"#) == searched())
        #expect(try await finding("SELECT max(name) FROM customers") == .searchesForExtreme(in: "customers"))
        #expect(try await finding("SELECT * FROM fts WHERE fts MATCH 'a'") == .readsNoTable)
        #expect(try await finding("SELECT 1") == .readsNoTable)
        #expect(try await finding("SELECT * FROM customers a JOIN customers b ON b.id = a.id") == everyRow("customers"))
        #expect(try await finding("INSERT INTO customers VALUES (1, 'a', 'b')") == nil)
        #expect(try await finding("SELECT * FROM customers ORDER BY name LIMIT 5") == everyRow("customers"))
        #expect(try await finding("SELECT * FROM customers LIMIT 5") == everyRow("customers", early: true))
        #expect(try await finding("SELECT * FROM customers a LEFT JOIN reviews b ON b.rating < a.id")
            == again(.tables(["reviews"]), forEachRowOf: "customers"))
        #expect(try await finding("SELECT *, (SELECT sum(rating) FROM reviews r WHERE r.customer = c.id) FROM customers c")
            == again(.tables(["reviews"]), forEachRowOf: "customers", early: true))
    }

    @Test func realPlansOfViews() async throws {
        let view = try await summary(of: "SELECT * FROM vv")
        #expect(view?.finding == everyRow("order items", others: 1))
        #expect(view?.unmatched == [])
        #expect(try await summary(of: "SELECT * FROM misnamed")?.finding == everyRow("customers"))
        #expect(try await summary(of: "SELECT * FROM outer_view")?.finding == everyRow("customers"))
        #expect(try await summary(of: "SELECT * FROM sqlite_schema")?.finding == everyRow("sqlite_schema"))
        #expect(try await summary(of: "SELECT * FROM sqlite_schema")?.unmatched == [])
    }
}
