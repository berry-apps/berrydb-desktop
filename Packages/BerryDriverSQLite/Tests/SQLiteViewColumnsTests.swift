import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryDriverSQLite

@Suite("Columns of a view in a SQLite file")
struct SQLiteViewColumnsTests {
    private static let tables = [
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, total INT, note TEXT)", "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)",
        "CREATE VIEW v1 AS SELECT id, total AS amount, total * 2 AS twice FROM orders",
    ]

    private func withDatabase(_ schema: [String], _ body: (any ViewColumnReading) async throws -> Void) async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        do {
            for sql in Self.tables + schema { for try await _ in connection.execute(sql) {} }
            try await body(try #require(connection.introspector as? any ViewColumnReading))
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    private func column(_ table: String, _ name: String) -> ViewColumns.Origin {
        .column(ViewColumnStep(table: TableRef(name: table), column: name))
    }

    /// SQLite looks through the views between, down to the table.
    @Test func aRenamedColumnKeepsItsOrigin() async throws {
        try await withDatabase([
            #"CREATE VIEW "odd "" view" (paid, "a b") AS SELECT v.amount, c.name FROM V1 v JOIN customers c USING (id)"#,
            "CREATE VIEW derived AS SELECT s.id FROM (SELECT total AS id FROM orders) s",
        ]) { reader in
            let v1 = try await reader.columns(ofView: TableRef(name: "v1"))
            #expect(v1 == ViewColumns(placed: [("id", column("orders", "id")), ("amount", column("orders", "total")), ("twice", .noSingleColumn)]))
            let odd = try await reader.columns(ofView: TableRef(name: #"odd " view"#))
            #expect(odd == ViewColumns(placed: [("paid", column("orders", "total")), ("a b", column("customers", "name"))]))
            #expect(try await reader.columns(ofView: TableRef(name: "derived")).origin(of: "id") == column("orders", "total"))
        }
    }

    /// SQLite would name the last branch.
    @Test func aUnionHasNoSingleColumn() async throws {
        try await withDatabase([
            "CREATE VIEW united AS SELECT id, note AS label FROM orders UNION ALL SELECT id, name FROM customers",
            "CREATE VIEW less AS SELECT id FROM orders except SELECT id FROM customers",
        ]) { reader in
            let united = try await reader.columns(ofView: TableRef(name: "united"))
            #expect(united == ViewColumns(placed: [("id", .noSingleColumn), ("label", .noSingleColumn)], isFoundInText: true))
            #expect(united.evidence(of: "id", readAt: nil).source == .definitionText)
            #expect(try await reader.columns(ofView: TableRef(name: "less")).origin(of: "id") == .noSingleColumn)
        }
    }

    @Test func aUnionInsideLeavesTheSourceUnknown() async throws {
        try await withDatabase([
            "CREATE VIEW united AS SELECT id FROM orders UNION SELECT id FROM customers", #"CREATE VIEW above AS SELECT id, 1 AS one FROM "United""#,
            "CREATE VIEW further AS SELECT id FROM above",
            "CREATE VIEW nested AS SELECT u.id FROM (SELECT id FROM orders UNION SELECT id FROM customers) u",
        ]) { reader in
            for name in ["above", "further", "nested"] {
                let columns = try await reader.columns(ofView: TableRef(name: name))
                #expect(columns.origin(of: "id") == .notKnown(.columnsNotResolved), "\(name)")
                #expect(!columns.isFoundInText && columns.gap == nil)
            }
            #expect(try await reader.columns(ofView: TableRef(name: "above")).origin(of: "one") == .noSingleColumn)
        }
    }

    @Test func aWordInATextIsNoUnion() {
        func union(_ text: String) -> SQLiteViewText.Union { SQLiteViewText.union(in: "v", among: ["v": text]) }
        #expect(union("CREATE VIEW v AS SELECT 'a union b' AS x, \"union\" -- union\n FROM t /* except */") == .none)
        #expect(union("CREATE VIEW v AS SELECT 1 Union SELECT 2") == .outermost)
        #expect(union("CREATE VIEW v AS SELECT (SELECT 1 INTERSECT SELECT 1)") == .inside)
        #expect(union("") == .inside)
        // Two views that name each other.
        let round = ["v": "CREATE VIEW v AS SELECT * FROM w", "w": "CREATE VIEW w AS SELECT * FROM v"]
        #expect(SQLiteViewText.union(in: "v", among: round) == .none)
    }

    /// A function that is read like a table is none of the file.
    @Test func aFunctionInFromIsNoTable() async throws {
        try await withDatabase(["CREATE VIEW parts AS SELECT e.value FROM orders, json_each(orders.note) e"]) { reader in
            let origin = try await reader.columns(ofView: TableRef(name: "parts")).origin(of: "value")
            #expect(origin == .notKnown(.columnsNotResolved) || origin == .noSingleColumn)
        }
    }

    /// `abs` has no answer for the smallest integer and fails when it is run
    /// (https://www.sqlite.org/lang_corefunc.html#abs).
    @Test func noStatementOfTheViewIsRun() async throws {
        try await withDatabase(["CREATE VIEW broken AS SELECT id, abs(-9223372036854775807 - 1) AS never FROM orders", "INSERT INTO orders (id) VALUES (1)"]) { reader in
            let heard = Heard()
            let broken = try await StatementText.$listener.withValue({ heard.add($0) }) { try await reader.columns(ofView: TableRef(name: "broken")) }
            #expect(broken.origin(of: "id") == column("orders", "id") && broken.origin(of: "never") == .noSingleColumn)
            #expect(heard.texts == [SQLiteViewText.listSQL, #"PRAGMA main.table_info("broken")"#, #"SELECT * FROM main."broken""#])
        }
    }

    @Test func aViewThatCannotBeCompiledHasAReason() async throws {
        try await withDatabase(["DROP TABLE orders"]) { reader in
            let broken = try await reader.columns(ofView: TableRef(name: "v1"))
            let gone = try await reader.columns(ofView: TableRef(name: "gone")), table = try await reader.columns(ofView: TableRef(name: "customers"))
            #expect(broken == ViewColumns(gap: .failed(code: "1")))
            #expect(gone == ViewColumns(gap: .notGiven) && table == ViewColumns(gap: .notGiven))
        }
    }
}
