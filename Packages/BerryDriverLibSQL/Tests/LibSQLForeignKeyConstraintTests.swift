import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverLibSQL

/// Runs against a real sqld from `BERRYDB_TEST_LIBSQL`; skipped when unset.
/// The answers are read by the code SQLite uses, whose tests cover the
/// cases; these show that the server takes the statements.
@Suite("Whole foreign keys on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil))
struct LibSQLForeignKeyConstraintTests {
    private static let drops = ["DROP TABLE IF EXISTS sqliteberry", "DROP TABLE IF EXISTS berry_fk_viewed", "DROP VIEW IF EXISTS berry_fk_view"]
        + ["orders", "notes", "customers"].map { "DROP TABLE IF EXISTS \"berry_fk_\($0)\"" }

    private var harness: DriverConformance {
        DriverConformance {
            let server = LibSQLTestServer.libsql!
            return try await LibSQLDriver.connect(.libsql(
                host: "http://\(server.host):\(server.port)", port: server.port,
                authToken: server.authToken, tlsMode: .disable
            ))
        }
    }

    private func table(_ name: String) -> TableRef { TableRef(name: "berry_fk_\(name)") }

    @Test func keysAndUniqueKeysAreReadAsOnSQLite() async throws {
        let connection = try await harness.makeConnection()
        try await harness.exec(connection, Self.drops + [
            #"CREATE TABLE berry_fk_customers ("ID" INTEGER PRIMARY KEY, a INT, b INT, UNIQUE (b, a))"#,
            """
            CREATE TABLE berry_fk_orders (
                id INTEGER PRIMARY KEY, c INT REFERENCES BERRY_FK_CUSTOMERS(iD) ON DELETE CASCADE,
                x INT, "y,z" INT, up INT REFERENCES berry_fk_orders, lost INT REFERENCES berry_fk_gone,
                FOREIGN KEY ("y,z", x) REFERENCES berry_fk_customers (b, a)
            )
            """,
            "CREATE UNIQUE INDEX berry_fk_whole ON berry_fk_orders (\"y,z\", x)",
            "CREATE UNIQUE INDEX berry_fk_part ON berry_fk_orders (c) WHERE x > 0",
            "CREATE UNIQUE INDEX berry_fk_expr ON berry_fk_orders (c, x + 1)",
            "CREATE TABLE berry_fk_notes (c INT REFERENCES berry_fk_customers)",
            "CREATE VIEW berry_fk_view AS SELECT a FROM berry_fk_customers",
            "CREATE TABLE berry_fk_viewed (c INT REFERENCES BERRY_FK_VIEW(A))",
            "CREATE TABLE sqliteberry (c INT REFERENCES berry_fk_notes(c))",
        ])
        do {
            let introspector = connection.introspector
            let out = try await introspector.foreignKeyConstraints(.from([table("orders")]))
            func pairs(_ column: String) -> [ForeignKeyConstraint.Pair]? {
                out.first { $0.pairs.first?.column == column }?.pairs
            }
            #expect(out.count == 4)
            #expect(Set(out.map(\.ordinal)).count == 4)
            #expect(pairs("c") == [.init(column: "c", referencedColumn: "ID")])
            #expect(pairs("up") == [.init(column: "up", referencedColumn: "id")])
            #expect(pairs("lost") == [.init(column: "lost", referencedColumn: nil)])
            #expect(pairs("y,z") == [.init(column: "y,z", referencedColumn: "b"), .init(column: "x", referencedColumn: "a")])
            #expect(out.first { $0.pairs[0].column == "c" }?.onDelete == .cascade)
            #expect(out.allSatisfy { $0.isEnforced == nil && $0.isValidated == nil && $0.name == nil })

            let around = try await introspector.foreignKeyConstraints(.touching([table("customers")]))
            #expect(around.map(\.source) == [table("notes"), table("orders"), table("orders")])
            #expect(around.allSatisfy { $0.target == table("customers") })
            let all = try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas))
            #expect(Set(all).isSuperset(of: out + around))

            let viewed = try #require(try await introspector.foreignKeyConstraints(.from([table("viewed")])).first)
            #expect(viewed.target == table("view"))
            #expect(viewed.pairs == [.init(column: "c", referencedColumn: "A")])

            // Only names that begin with `sqlite_` are SQLite's own.
            let named = TableRef(name: "sqliteberry")
            #expect(try await introspector.foreignKeyConstraints(.touching([table("notes")])).map(\.source) == [table("notes"), named])
            #expect(try await introspector.tableRefs(in: .allUserSchemas).contains(named))
            #expect(try await introspector.objectSummaries(scope: .allUserSchemas).contains { $0.ref == named })
            #expect(try await introspector.objects(in: nil).contains { $0.name == "sqliteberry" })
            #expect(try await introspector.foreignKeys(scope: .allUserSchemas).contains { $0.source == named })

            let refs = try await introspector.tableRefs(in: .allUserSchemas)
            #expect(Set(refs).isSuperset(of: [table("customers"), table("orders"), table("notes")]))

            let details = try await introspector.tableDetails([table("orders"), table("notes")])
            #expect(Set(details[0].uniqueKeys ?? []) == [
                UniqueKey(name: nil, columns: ["id"]), UniqueKey(name: "berry_fk_whole", columns: ["y,z", "x"]),
            ])
            #expect(details[1].uniqueKeys == [])
            #expect(try await introspector.tableDetail(table("orders")).uniqueKeys == details[0].uniqueKeys)
        } catch {
            try? await harness.exec(connection, Self.drops)
            await connection.close()
            throw error
        }
        try await harness.exec(connection, Self.drops)
        await connection.close()
    }
}
