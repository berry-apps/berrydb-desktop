import BerryDriverKit
import Testing

@testable import BerryDriverPostgres

/// The statements made from catalog rows, and their order in a backup. What
/// the server itself prints and accepts is covered by the backup round trip.
@Suite("PostgreSQL table DDL")
struct PostgresTableDDLTests {
    private static func orders() -> PostgresCatalog {
        var catalog = PostgresCatalog()
        catalog.searchPath = ["public"]
        catalog.relations = [
            .init(oid: 1, schema: "public", name: "a_orders", kind: "r"), .init(oid: 2, schema: "public", name: "customers", kind: "r"),
        ]
        catalog.columns = [
            .init(relation: 1, number: 1, name: "id", type: "bigint", isNotNull: true, identity: "a", baseType: 20),
            .init(relation: 1, number: 2, name: "customer_id", type: "integer", baseType: 23),
            .init(relation: 1, number: 3, name: "code", type: "character varying(10)", expression: "'x'::character varying", baseType: 1043),
            .init(relation: 1, number: 4, name: "doubled", type: "integer", generated: "s", expression: "(id * 2)", baseType: 23),
            .init(relation: 2, number: 1, name: "id", type: "integer", isNotNull: true, baseType: 23),
        ]
        catalog.constraints = [
            .init(oid: 10, relation: 1, name: "a_orders_pkey", type: "p", definition: "PRIMARY KEY (id)", index: 20),
            .init(oid: 11, relation: 1, name: "code_key", type: "u", definition: "UNIQUE (code)", index: 21),
            .init(oid: 12, relation: 1, name: "code_check", type: "c", definition: "CHECK (code <> '')"),
            .init(oid: 13, relation: 1, name: "customer", type: "f", definition: "FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE"),
        ]
        catalog.indexes = [
            .init(oid: 20, relation: 1, schema: "public", name: "a_orders_pkey", definition: "CREATE UNIQUE INDEX a_orders_pkey", isOfConstraint: true),
            .init(oid: 21, relation: 1, schema: "public", name: "code_key", definition: "CREATE UNIQUE INDEX code_key", isOfConstraint: true),
            .init(oid: 22, relation: 1, schema: "public", name: "by_code", definition: "CREATE INDEX by_code ON public.a_orders USING btree (code) WHERE (code IS NOT NULL)"),
        ]
        catalog.sequences = [
            .init(oid: 30, schema: "public", name: "a_orders_id_seq", start: 100, increment: 10, minimum: 1, owner: 1, ownerColumn: 1, isIdentity: true),
        ]
        return catalog
    }

    private func statements(_ entries: [SchemaDump.Entry]) -> [String] { entries.flatMap(\.statements) }

    @Test func includesForeignKeyUniqueCheckAndIndexes() throws {
        let catalog = Self.orders()
        let text = catalog.text(of: catalog.relations[0])
        #expect(text.hasPrefix("CREATE TABLE \"public\".\"a_orders\" ("))
        #expect(text.contains("\"id\" bigint NOT NULL GENERATED ALWAYS AS IDENTITY (INCREMENT BY 10 START WITH 100)"))
        #expect(text.contains("\"code\" character varying(10) DEFAULT 'x'::character varying"))
        #expect(text.contains("\"doubled\" integer GENERATED ALWAYS AS ((id * 2)) STORED"))
        for constraint in catalog.constraints {
            #expect(text.contains("CONSTRAINT \"\(constraint.name)\" \(constraint.definition)"))
        }
        // The index of a constraint is made by the constraint.
        #expect(text.components(separatedBy: "INDEX").count == 2)
        #expect(text.contains("CREATE INDEX by_code ON public.a_orders USING btree (code) WHERE (code IS NOT NULL);"))

        let parts = catalog.parts(of: catalog.relations[0])
        #expect(!parts.create.contains("CONSTRAINT"))
        #expect(parts.indexes.count == 1)
        #expect(parts.constraints.count == 3)
        #expect(parts.foreignKeys.count == 1)
    }

    @Test func enumColumnTypeCreatedBeforeTable() throws {
        var catalog = Self.orders()
        // An array of the type counts as the type.
        catalog.types = [
            .init(oid: 40, schema: "public", name: "state", kind: "e", labels: "'open', 'done'"),
            .init(oid: 41, schema: "public", name: "_state", kind: "b", arrayOf: 40),
        ]
        catalog.dependencies = [.init(object: "r1", needed: "t41"), .init(object: "r1", needed: "r2", isForCreation: false)]
        for wholeDatabase in [true, false] {
            var builder = PostgresDumpBuilder(catalog)
            let dump = builder.build(
                of: [SchemaObject(kind: .table, name: "a_orders", database: "public")], wholeDatabase: wholeDatabase
            )
            let kinds = dump.beforeRows.map { "\($0.kind) \($0.name)" }
            let type = try #require(kinds.firstIndex(of: "TYPE state"))
            let table = try #require(kinds.firstIndex(of: "TABLE a_orders"))
            #expect(type < table)
            // The table a key names is not written unasked, but it is named.
            #expect(kinds.contains("TABLE customers") == wholeDatabase)
            #expect(dump.leftOut == (wholeDatabase ? [] : [
                .init(kind: "table", name: "public.customers", reason: .needs("public.a_orders")),
            ]))
        }
    }

    @Test func extensionEmittedBeforeDependentTable() throws {
        var catalog = Self.orders()
        catalog.extensions = [
            .init(oid: 50, name: "citext", schema: "public"), .init(oid: 51, name: "hstore", schema: "extra"),
        ]
        catalog.dependencies = [.init(object: "r2", extensionID: 50)]
        var builder = PostgresDumpBuilder(catalog)
        let dump = builder.build(of: [SchemaObject(kind: .table, name: "customers", database: "public")], wholeDatabase: false)
        #expect(dump.beforeRows.map(\.kind) == ["EXTENSION", "TABLE"])
        #expect(dump.beforeRows[0].statements == [#"CREATE EXTENSION IF NOT EXISTS "citext" WITH SCHEMA "public""#])

        var whole = PostgresDumpBuilder(catalog)
        #expect(whole.build(of: [], wholeDatabase: true).beforeRows.map(\.name).starts(with: ["extra", "citext", "hstore"]))
    }

    /// The rows go in between the table and its constraints, with what the
    /// driver would hand on as bytes read as text.
    @Test func constraintsFollowTheRows() throws {
        var catalog = Self.orders()
        catalog.columns.append(.init(relation: 2, number: 2, name: "tags", type: "text[]", baseType: 1009))
        catalog.dependencies = [.init(object: "r1", needed: "r2", isForCreation: false)]
        var builder = PostgresDumpBuilder(catalog)
        let dump = builder.build(of: [], wholeDatabase: true)
        #expect(!statements(dump.beforeRows).contains { $0.contains("CONSTRAINT") })
        #expect(dump.afterRows.map(\.kind) == ["INDEXES", "CONSTRAINTS", "FOREIGN KEYS"])
        // For a file of rows only, a referenced table comes first.
        #expect(dump.rows.map(\.name) == ["customers", "a_orders"])
        #expect(dump.rows[0].query == #"SELECT "id", "tags"::text AS "tags" FROM ONLY "public"."customers""#)
        #expect(dump.rows[1].rules == TableInsertRules(generatedColumns: ["doubled"], identity: .overridingSystemValue, identityColumn: "id"))
    }

    /// The settings of a person's session, which a statement that fails leaves
    /// as the file set them. The path is always among them: the keys and
    /// defaults name their tables and sequences without a schema, and the
    /// session that runs the file may look elsewhere first.
    @Test func statementsAloneSetOnlyWhatTheyNeed() {
        func opening(_ change: (inout PostgresCatalog) -> Void) -> [String] {
            var catalog = Self.orders()
            change(&catalog)
            var builder = PostgresDumpBuilder(catalog)
            let dump = builder.build(
                of: [SchemaObject(kind: .table, name: "customers", database: "public")], wholeDatabase: false, forBackup: false
            )
            #expect(dump.closing == PostgresDumpBuilder.settings.puttingBack)
            return dump.opening
        }
        let saving = PostgresDumpBuilder.settings.saving
        let path = #"SELECT pg_catalog.set_config('search_path', '"public"', false)"#
        #expect(opening { _ in } == [saving, path])
        #expect(opening { $0.searchPath = [] } == [saving, #"SELECT pg_catalog.set_config('search_path', '""', false)"#])
        #expect(opening { $0.searchPath = ["sales", "public"] }
            == [saving, #"SELECT pg_catalog.set_config('search_path', '"sales", "public"', false)"#])
        #expect(opening { $0.dateStyle = "German, DMY" } == [saving, path, "SET datestyle = 'German, DMY'"])
        #expect(opening { $0.intervalStyle = "sql_standard" } == [saving, path, "SET intervalstyle = 'sql_standard'"])
        #expect(opening { $0.standardStrings = "off" } == [saving, path, "SET standard_conforming_strings = off"])
        #expect(opening {
            $0.routines = [.init(oid: 60, schema: "public", signature: "next_id()", kind: "f", definition: "CREATE FUNCTION next_id()")]
            $0.dependencies = [.init(object: "r2", needed: "f60")]
        } == [saving, path, "SET check_function_bodies = off"])

        var backup = PostgresDumpBuilder(Self.orders())
        #expect(backup.build(of: [], wholeDatabase: true).opening == [
            saving, path, "SET check_function_bodies = off", "SET standard_conforming_strings = on",
            "SET datestyle = 'ISO, MDY'", "SET intervalstyle = 'postgres'",
        ])
    }

    @Test func anObjectThatIsGoneIsNamed() {
        var builder = PostgresDumpBuilder(Self.orders())
        let dump = builder.build(of: [SchemaObject(kind: .view, name: "gone", database: "public")], wholeDatabase: false)
        #expect(dump.leftOut == [.init(kind: "view", name: "public.gone", reason: .notFound)])
    }
}
