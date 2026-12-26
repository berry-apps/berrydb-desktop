import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite whole foreign keys")
struct SQLiteForeignKeyConstraintTests {
    private func withDatabase(
        _ schema: [String], _ body: (any Introspector) async throws -> Void
    ) async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        do {
            for sql in schema { for try await _ in connection.execute(sql) {} }
            try await body(connection.introspector)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    private func table(_ name: String) -> TableRef { TableRef(name: name) }

    private func key(
        _ source: String, _ ordinal: Int = 0, to target: String, _ pairs: [(String, String?)],
        onDelete: ForeignKeyAction = .noAction, onUpdate: ForeignKeyAction = .noAction
    ) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: table(source), target: table(target), ordinal: ordinal,
            pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) },
            onDelete: onDelete, onUpdate: onUpdate, isEnforced: nil, isValidated: nil
        )
    }

    // MARK: - Keys

    /// The columns come in the key's order, not the table's, and the key
    /// says nothing about enforcement or about rows, which SQLite does not
    /// record.
    @Test func aKeyOfTwoColumnsIsOneKeyInItsOwnOrder() async throws {
        try await withDatabase([
            "CREATE TABLE parent (a, b, PRIMARY KEY (b, a))",
            "CREATE TABLE child (x, y, FOREIGN KEY (y, x) REFERENCES parent (b, a) ON DELETE CASCADE ON UPDATE SET NULL)",
        ]) { (introspector) async throws -> Void in
            #expect(try await introspector.foreignKeyConstraints(.from([table("child")])) == [
                key("child", to: "parent", [("y", "b"), ("x", "a")], onDelete: .cascade, onUpdate: .setNull),
            ])
        }
    }

    @Test func twoKeysToOneTableStayTwo() async throws {
        try await withDatabase([
            "CREATE TABLE addresses (id INTEGER PRIMARY KEY)",
            "CREATE TABLE orders (shipping REFERENCES addresses (id), billing REFERENCES addresses (id))",
        ]) { introspector in
            let keys = try await introspector.foreignKeyConstraints(.touching([table("addresses")]))
            #expect(keys.count == 2)
            #expect(Set(keys.map(\.ordinal)) == [0, 1])
            #expect(Set(keys.map { $0.pairs.map(\.column) }) == [["shipping"], ["billing"]])
        }
    }

    @Test func eachReachReadsItsOwnKeys() async throws {
        let schema = [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY)",
            "CREATE TABLE addresses (id INTEGER PRIMARY KEY, customer REFERENCES customers (id))",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, address REFERENCES addresses (id))",
            "CREATE TABLE tree (id INTEGER PRIMARY KEY, up REFERENCES tree (id))",
        ]
        try await withDatabase(schema) { (introspector) async throws -> Void in
            let address = key("addresses", to: "customers", [("customer", "id")])
            let order = key("orders", to: "addresses", [("address", "id")])
            let tree = key("tree", to: "tree", [("up", "id")])

            #expect(try await introspector.foreignKeyConstraints(.touching([table("addresses")])) == [address, order])
            #expect(try await introspector.foreignKeyConstraints(.from([table("addresses")])) == [address])
            #expect(try await introspector.foreignKeyConstraints(.from([table("customers")])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.touching([table("tree")])) == [tree])
            #expect(try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas)) == [address, order, tree])
            #expect(try await introspector.foreignKeyConstraints(.touching([])).isEmpty)
            #expect(try await introspector.foreignKeyConstraints(.from([table("nowhere")])).isEmpty)
        }
    }

    /// The pragma reports the parent as the key spells it; the diagram joins
    /// by exact name. `t.g` is a generated column, which `table_info` hides.
    @Test func parentNamesHaveTheirTablesSpelling() async throws {
        try await withDatabase([
            #"CREATE TABLE customers ("ID" INTEGER PRIMARY KEY, g INT GENERATED ALWAYS AS (1) VIRTUAL UNIQUE)"#,
            "CREATE TABLE orders (c REFERENCES CUSTOMERS(iD))",
            "CREATE TABLE notes (c REFERENCES Customers)",
            "CREATE TABLE marks (c REFERENCES customers(G))",
        ]) { (introspector) async throws -> Void in
            #expect(try await introspector.foreignKeyConstraints(.touching([table("customers")])) == [
                key("marks", to: "customers", [("c", "g")]),
                key("notes", to: "customers", [("c", "ID")]),
                key("orders", to: "customers", [("c", "ID")]),
            ])
        }
    }

    /// SQLite ignores the case of ASCII letters only, and `é` in its two
    /// Unicode forms is two names.
    @Test func namesThatOnlyLookAlikeStayApart() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        try await withDatabase([
            "CREATE TABLE äpfel (a INTEGER PRIMARY KEY)", "CREATE TABLE Äpfel (b INTEGER PRIMARY KEY)",
            "CREATE TABLE \(composed) (c INTEGER PRIMARY KEY)", "CREATE TABLE \(decomposed) (d INTEGER PRIMARY KEY)",
            "CREATE TABLE child (x REFERENCES Äpfel, y REFERENCES \(decomposed))",
        ]) { introspector in
            let keys = try await introspector.foreignKeyConstraints(.from([table("child")]))
            #expect(Set(keys.map { $0.pairs[0].referencedColumn }) == ["b", "d"])
            let inbound = try await introspector.foreignKeyConstraints(.touching([table(composed)]))
            #expect(inbound.isEmpty)
        }
    }

    @Test func ofAParentThatIsMissingOnlyTheNamedColumnIsKnown() async throws {
        try await withDatabase([
            "CREATE TABLE bare (x)",
            "CREATE TABLE child (a REFERENCES gone, b REFERENCES gone (id), c REFERENCES bare, d REFERENCES bare (nope))",
        ]) { introspector in
            let keys = try await introspector.foreignKeyConstraints(.from([table("child")]))
            let byColumn = Dictionary(uniqueKeysWithValues: keys.map { ($0.pairs[0].column, $0) })
            #expect(byColumn["a"]?.target == table("gone"))
            #expect(byColumn["a"]?.pairs[0].referencedColumn == nil)
            #expect(byColumn["b"]?.pairs[0].referencedColumn == "id")
            // Without a primary key there is nothing the key could mean.
            #expect(byColumn["c"]?.pairs[0].referencedColumn == nil)
            #expect(byColumn["d"]?.pairs[0].referencedColumn == "nope")
        }
    }

    /// SQLite accepts such a key and refuses the first write under it. The
    /// columns of `broken` cannot be read, which must not end the read.
    @Test func aViewAsTheParentHasItsOwnNameAndTheColumnAsWritten() async throws {
        try await withDatabase([
            "CREATE TABLE base (id INTEGER PRIMARY KEY)", "CREATE VIEW v AS SELECT id FROM base",
            "CREATE TABLE gone (id)", "CREATE VIEW broken AS SELECT id FROM gone", "DROP TABLE gone",
            "CREATE TABLE a (x REFERENCES V(ID))", "CREATE TABLE b (x REFERENCES v)", "CREATE TABLE c (x REFERENCES Broken(id))",
        ]) { (introspector) async throws -> Void in
            #expect(try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas)) == [
                key("a", to: "v", [("x", "ID")]), key("b", to: "v", [("x", nil)]), key("c", to: "broken", [("x", "id")]),
            ])
        }
    }

    /// Only names that begin with `sqlite_` are SQLite's own.
    @Test func aTableNamedLikeAnInternalOneIsListed() async throws {
        try await withDatabase([
            "CREATE TABLE sqlitex (id INTEGER PRIMARY KEY AUTOINCREMENT)",
            "CREATE TABLE SQLITEdata (x REFERENCES sqlitex (id))",
        ]) { (introspector) async throws -> Void in
            let tables = [table("SQLITEdata"), table("sqlitex")]
            #expect(try await introspector.tableRefs(in: .allUserSchemas) == tables)
            #expect(try await introspector.objectSummaries(scope: .allUserSchemas).map(\.ref) == tables)
            #expect(try await introspector.objects(in: nil).map(\.name) == ["SQLITEdata", "sqlitex"])
            #expect(try await introspector.foreignKeyConstraints(.touching([table("sqlitex")])) == [
                key("SQLITEdata", to: "sqlitex", [("x", "id")]),
            ])
        }
    }

    @Test func namesWithCommasQuotesAndCapitalsAreReadWhole() async throws {
        try await withDatabase([
            #"CREATE TABLE "Or,der ""x"" it's" ("Na,me" INT, "q""Q'" INT, PRIMARY KEY ("Na,me", "q""Q'"))"#,
            #"CREATE TABLE "Li,ne" ("a,b" INT, "c""d" INT, FOREIGN KEY ("a,b", "c""d") REFERENCES "Or,der ""x"" it's")"#,
        ]) { introspector in
            let parent = #"Or,der "x" it's"#
            #expect(try await introspector.foreignKeyConstraints(.touching([table(parent)])) == [
                key("Li,ne", to: parent, [("a,b", "Na,me"), (#"c"d"#, #"q"Q'"#)]),
            ])
            let detail = try #require(try await introspector.tableDetails([table(parent)]).first)
            #expect(detail.uniqueKeys == [UniqueKey(name: nil, columns: ["Na,me", #"q"Q'"#])])
        }
    }

    // MARK: - Tables and unique keys

    @Test func tableRefsListTablesOnly() async throws {
        try await withDatabase([
            "CREATE TABLE b (id INTEGER PRIMARY KEY AUTOINCREMENT)", "CREATE TABLE a (x)", "CREATE VIEW v AS SELECT x FROM a",
        ]) { (introspector) async throws -> Void in
            #expect(try await introspector.tableRefs(in: .allUserSchemas) == [table("a"), table("b")])
        }
    }

    @Test func onlyIndexesOverEveryRowAndWholeColumnsAreUniqueKeys() async throws {
        try await withDatabase([
            "CREATE TABLE t (id INTEGER PRIMARY KEY, a INT UNIQUE, b INT, c INT, d INT)",
            "CREATE UNIQUE INDEX whole ON t (c, b)",
            "CREATE UNIQUE INDEX part ON t (b) WHERE c > 0",
            "CREATE UNIQUE INDEX expression ON t (d, b + 1)",
            "CREATE INDEX plain ON t (d)",
            "CREATE TABLE pair (p INT, q INT, PRIMARY KEY (q, p)) WITHOUT ROWID",
            "CREATE TABLE none (x)",
        ]) { introspector in
            let details = try await introspector.tableDetails([table("t"), table("pair"), table("none")])
            let keys = details.map(\.uniqueKeys)
            #expect(Set(try #require(keys[0])) == [
                UniqueKey(name: nil, columns: ["id"]), UniqueKey(name: nil, columns: ["a"]),
                UniqueKey(name: "whole", columns: ["c", "b"]),
            ])
            #expect(keys[0]?.count == 3)
            #expect(keys[1] == [UniqueKey(name: nil, columns: ["q", "p"])])
            #expect(keys[2] == [])
            #expect(try await introspector.tableDetail(table("t")).uniqueKeys == keys[0])
        }
    }

    // MARK: - Cost

    /// A key that points at a table can only be found by asking every table
    /// for its keys, so this is bounded by the size of the schema.
    @Test func aLargeSchemaIsReadInAStatementOrTwo() async throws {
        let tables = 5_000
        var script = ["BEGIN", "CREATE TABLE hub (id INTEGER PRIMARY KEY)"]
        for i in 1...tables {
            script.append("CREATE TABLE t\(i) (id INTEGER PRIMARY KEY, a REFERENCES \(i == 1 ? "hub" : "t\(i - 1)") (id), b REFERENCES HUB)")
        }
        try await withDatabase(script + ["COMMIT"]) { introspector in
            let clock = ContinuousClock()
            var found = 0
            let one = try await clock.measure { found = try await introspector.foreignKeyConstraints(.touching([table("t2500")])).count }
            #expect(found == 3)
            let all = try await clock.measure { found = try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas)).count }
            #expect(found == 2 * tables)
            print("SQLiteForeignKeyConstraintTests \(tables) tables: one table \(one), whole file \(all)")
        }
    }
}
