import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Plan summary")
struct PlanSummaryTests {
    private func everyRow(
        _ names: String..., unmatched: [String] = [], early: Bool = false, others: Int = 0
    ) -> PlanSummary {
        .readsEveryRow(.init(names: names, unmatched: unmatched, mayStopEarly: early, othersSearched: others))
    }

    private func searched(range: Bool = false, virtual: Bool = false, triggers: Bool = false) -> PlanSummary {
        .searchesEveryTable(.init(hasRange: range, hasVirtualTable: virtual, hidesTriggers: triggers))
    }

    @Test func aFullReadNamesTheTable() {
        #expect(SQLitePlan.summary("SCAN c", of: "SELECT * FROM customers c") == everyRow("customers"))
        #expect(SQLitePlan.summary("SCAN a\nSCAN b\nSCAN c", of: "SELECT * FROM orders a, products b, customers c, orders d")
            == everyRow("orders", "products", "customers"))
        // One table under two names.
        #expect(SQLitePlan.summary("SCAN a\nSCAN b", of: "SELECT * FROM orders a, orders b") == everyRow("orders"))
    }

    @Test func theOtherTablesAreCountedOnlyWhenAllAreSearched() {
        let statement = "SELECT * FROM orders o JOIN customers c JOIN products p"
        let search = "USING INTEGER PRIMARY KEY (rowid=?)"
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c \(search)\nSEARCH p \(search)", of: statement)
            == everyRow("orders", others: 2))
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c \(search)\nSCAN p USING INDEX i", of: statement) == everyRow("orders"))
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c \(search)\nSEARCH p", of: statement) == everyRow("orders"))
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c \(search)\nJUGGLE p", of: statement) == everyRow("orders"))
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c \(search)\nUSING INDEX i FOR IN-OPERATOR", of: statement) == everyRow("orders"))
        // The table that is read in full is searched too.
        #expect(SQLitePlan.summary("SCAN e\nSEARCH m \(search)", of: "SELECT * FROM employees e JOIN employees m")
            == everyRow("employees"))
    }

    /// The plan is the same with and without LIMIT.
    @Test func aReadThatCanEndEarlyIsNotSaidToBeWhole() {
        #expect(SQLitePlan.summary("SCAN customers", of: "SELECT * FROM customers LIMIT 3") == everyRow("customers", early: true))
        #expect(SQLitePlan.summary("SCAN customers EXISTS", of: "SELECT 1 WHERE EXISTS (SELECT 1 FROM customers)")
            == everyRow("customers", early: true))
        #expect(SQLitePlan.summary("SCAN CONSTANT ROW\nSCALAR SUBQUERY 1\n  SCAN customers", of: "SELECT (SELECT id FROM customers)")
            == everyRow("customers", early: true))
        #expect(SQLitePlan.summary("SCAN orders", of: "SELECT * FROM open_orders") == everyRow("orders", early: true))
    }

    @Test func aNameThatIsNotMatchedIsStillReadInFull() {
        #expect(SQLitePlan.summary("SCAN o\nSEARCH zz USING INTEGER PRIMARY KEY (rowid=?)", of: "SELECT * FROM open_orders")
            == everyRow("o", unmatched: ["o"], early: true))
    }

    /// The table is searched by index as well, after the filter was filled.
    @Test func aBloomFilterReadsItsTable() {
        #expect(SQLitePlan.summary(
            "SEARCH o USING INDEX i (status=?)\nBLOOM FILTER ON c (id=?)\nSEARCH c USING INTEGER PRIMARY KEY (rowid=?)",
            of: "SELECT * FROM orders o JOIN customers c"
        ) == everyRow("customers", others: 1))
    }

    @Test func aWholeIndexIsNotEveryRow() {
        let statement = "SELECT * FROM orders"
        #expect(SQLitePlan.summary("SCAN orders USING COVERING INDEX i", of: statement)
            == .readsWholeIndex(.init(index: "i", table: "orders", others: 0, tableRead: .none, mayStopEarly: false)))
        #expect(SQLitePlan.summary("SCAN orders USING INDEX i", of: statement)
            == .readsWholeIndex(.init(index: "i", table: "orders", others: 0, tableRead: .throughIndex, mayStopEarly: false)))
        #expect(SQLitePlan.summary("SCAN a USING COVERING INDEX i\nSEARCH b USING INDEX j (x=?)", of: "SELECT * FROM orders a, orders b")
            == .readsWholeIndex(.init(index: "i", table: "orders", others: 0, tableRead: .elsewhere, mayStopEarly: false)))
        #expect(SQLitePlan.summary("SCAN a USING COVERING INDEX i\nSCAN b USING COVERING INDEX j", of: "SELECT * FROM orders a, customers b LIMIT 1")
            == .readsWholeIndex(.init(index: "i", table: "orders", others: 1, tableRead: .none, mayStopEarly: true)))
    }

    @Test func aTemporaryIndexComesFirst() {
        let statement = "SELECT * FROM orders o JOIN customers c ON c.city = o.status"
        #expect(SQLitePlan.summary("SCAN o\nBLOOM FILTER ON c (city=?)\nSEARCH c USING AUTOMATIC COVERING INDEX (city=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city"]))
        #expect(SQLitePlan.summary("SCAN o\nSEARCH c USING AUTOMATIC PARTIAL COVERING INDEX (city=? AND name=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: ["city", "name"]))
        // Part of a column name that holds ` AND `.
        #expect(SQLitePlan.summary("SEARCH c USING AUTOMATIC COVERING INDEX (a AND b=?)", of: statement)
            == .buildsTemporaryIndex(on: "customers", columns: []))
        // No index can be made on a name that is not known, nor on a result.
        #expect(SQLitePlan.summary("SEARCH zz USING AUTOMATIC COVERING INDEX (city=?)", of: "SELECT * FROM open_orders")
            == .buildsTemporaryIndex(on: "zz", columns: []))
        #expect(SQLitePlan.summary(
            "MATERIALIZE q\n  SCAN orders\nSCAN c\nSEARCH q USING AUTOMATIC COVERING INDEX (n=?)",
            of: "SELECT * FROM customers c JOIN (SELECT count(*) n FROM orders) q ON q.n = c.id"
        ) == everyRow("orders", "customers"))
    }

    @Test func searchesAreSaidToBeSearches() {
        let statement = "SELECT * FROM customers WHERE id = 1"
        #expect(SQLitePlan.summary("SEARCH customers USING INTEGER PRIMARY KEY (rowid=?)", of: statement) == searched())
        #expect(SQLitePlan.summary("SEARCH customers USING INTEGER PRIMARY KEY (rowid>?)", of: statement) == searched(range: true))
        #expect(SQLitePlan.summary("SEARCH customers USING INDEX i (ANY(a) AND b=?)", of: statement) == searched(range: true))
        #expect(SQLitePlan.summary("SEARCH customers USING INDEX i (city=?)", of: "UPDATE customers SET name = '' WHERE city = 'x'")
            == searched(triggers: true))
        #expect(SQLitePlan.summary("SEARCH customers USING INDEX i (city=?)\nSCAN j VIRTUAL TABLE INDEX 1:", of: "SELECT * FROM customers, json_each('[]') j")
            == searched(virtual: true))
    }

    /// Never "No table is read in full".
    @Test func whatIsNotCertainIsNotCalledSearched() {
        let statement = "SELECT max(name) FROM customers"
        #expect(SQLitePlan.summary("SEARCH customers", of: statement) == .searchesForExtreme(in: "customers"))
        #expect(SQLitePlan.summary("SEARCH customers USING COVERING INDEX i", of: statement) == .searchesForExtreme(in: "customers"))
        #expect(SQLitePlan.summary("SEARCH customers USING INDEX i (a=?)\nJUGGLE orders", of: statement) == .unknownStep("JUGGLE orders"))
        #expect(SQLitePlan.summary("SCAN x", of: "WITH x AS (SELECT * FROM customers x) SELECT * FROM x")
            == everyRow("x", unmatched: ["x"]))
    }

    @Test func noTableAtAll() {
        #expect(SQLitePlan.summary("SCAN CONSTANT ROW", of: "SELECT 1") == .readsNoTable(hidesTriggers: false))
        #expect(SQLitePlan.summary("SCAN fts VIRTUAL TABLE INDEX 0:M1", of: "SELECT * FROM fts WHERE fts MATCH 'a'")
            == .readsNoTable(hidesTriggers: false))
        #expect(SQLitePlan.summary("SCAN 2-ROW VALUES CLAUSE", of: "INSERT INTO customers VALUES (1), (2)")
            == .readsNoTable(hidesTriggers: true))
        #expect(SQLitePlan.summary("SCAN CONSTANT ROW\nUSING ROWID SEARCH ON TABLE orders FOR IN-OPERATOR", of: "SELECT 1 IN (SELECT id FROM orders)")
            == searched())
        #expect(SQLitePlan.summary(
            "CO-ROUTINE t\n  SETUP\n    SCAN CONSTANT ROW\n  RECURSIVE STEP\n    SCAN t\nSCAN t",
            of: "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t LIMIT 5) SELECT * FROM t"
        ) == .readsNoTable(hidesTriggers: false))
    }

    // MARK: Plans of the SQLite of this Mac

    /// What the summary says for `statement` on a database with a view, an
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
            #"CREATE VIEW vv AS SELECT o.id, zz.name FROM "order items" o JOIN customers zz ON zz.id = o.customer"#,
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
        await connection.close()
        let objects = ["customers", "order items", "fts"].map { SchemaObject(kind: .table, name: $0) }
            + [SchemaObject(kind: .view, name: "vv")]
        let raw = RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows)
        guard case .plan(_, let summary) = PlanReader.read(raw, statement: statement, objects: objects, driver: .sqlite)
        else { return nil }
        return summary
    }

    @Test func realPlans() async throws {
        #expect(try await summary(of: "SELECT * FROM customers c WHERE city = 'x'") == everyRow("customers"))
        #expect(try await summary(of: "SELECT * FROM main.customers") == everyRow("customers"))
        #expect(try await summary(of: "SELECT * FROM customers WHERE id = 3") == searched())
        #expect(try await summary(of: "SELECT * FROM customers WHERE id > 3") == searched(range: true))
        #expect(try await summary(of: #"SELECT * FROM "order items" WHERE "a b" = 1"#) == searched())
        #expect(try await summary(of: "SELECT max(name) FROM customers") == .searchesForExtreme(in: "customers"))
        #expect(try await summary(of: "SELECT * FROM fts WHERE fts MATCH 'a'") == .readsNoTable(hidesTriggers: false))
        #expect(try await summary(of: "SELECT 1") == .readsNoTable(hidesTriggers: false))
        #expect(try await summary(of: "SELECT * FROM customers a JOIN customers b ON b.id = a.id") == everyRow("customers"))
        #expect(try await summary(of: "SELECT * FROM vv") == everyRow("o", unmatched: ["o"], early: true))
        #expect(try await summary(of: "INSERT INTO customers VALUES (1, 'a', 'b')") == nil)
    }
}
