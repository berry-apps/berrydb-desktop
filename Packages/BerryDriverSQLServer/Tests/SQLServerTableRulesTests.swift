import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

@Suite("Rules of a SQL Server index from its catalog row")
struct SQLServerIndexRulesTests {
    @Test func theOptionsOfAnIndexAreKept() {
        var index = SQLServerCatalog.Index(object: 1, name: "i", type: 2, isUnique: true)
        index.columns = [.init(name: "a", isDescending: false, isIncluded: false)]
        #expect(SQLServerIntrospector.index(index).properties == nil)
        index.options = ["IGNORE_DUP_KEY = ON"]
        index.hasFilter = true
        let rules = SQLServerIntrospector.index(index)
        #expect(rules.properties == ["IGNORE_DUP_KEY = ON"] && rules.unknown == ["filter"])
    }

    @Test func theFirstRowOfAnObjectCounts() {
        var catalog = SQLServerCatalog()
        catalog.objects = ["SELECT 1", "SELECT 2"].map {
            .init(id: 7, schema: "dbo", name: "v", type: "V", definition: $0)
        }
        let view = TableRef(database: "dbo", name: "v")
        #expect(SQLServerIntrospector.rules(of: [view], in: catalog)[view]?.viewText == "SELECT 1")
    }

    @Test func theKindIsThatOfTheTable() {
        var catalog = SQLServerCatalog()
        catalog.objects = [
            .init(id: 7, schema: "dbo", name: "orders_history", type: "U", kind: .history),
            .init(id: 8, schema: "dbo", name: "latest", type: "V", definition: "SELECT 1"),
        ]
        let refs = ["orders_history", "latest"].map { TableRef(database: "dbo", name: $0) }
        let rules = SQLServerIntrospector.rules(of: refs, in: catalog)
        #expect(refs.map { rules[$0]?.tableKind } == [.history, nil] && refs.map { rules[$0]?.options } == [nil, nil])
    }

    @Test func aDescriptionBelongsToTheTableOrToItsColumn() {
        var catalog = SQLServerCatalog()
        catalog.objects = [
            .init(id: 7, schema: "dbo", name: "orders", type: "U"), .init(id: 8, schema: "dbo", name: "buyer", type: "U"),
        ]
        func property(_ name: String, _ value: String, of object: Int64, _ levels: [String]) -> SQLServerCatalog.Property {
            .init(name: name, value: value, object: object, levels: ["SCHEMA", "dbo", "TABLE"] + levels)
        }
        catalog.properties = [
            property("MS_Description", "a column", of: 7, ["orders", "COLUMN", "id"]),
            property("Owner", "sales", of: 7, ["orders"]), property("MS_Description", "Orders of the shop", of: 7, ["orders"]),
            property("MS_Description", "a key", of: 8, ["buyer", "CONSTRAINT", "buyer_key"]),
        ]
        let refs = ["orders", "buyer"].map { TableRef(database: "dbo", name: $0) }
        let rules = SQLServerIntrospector.rules(of: refs, in: catalog)
        #expect(refs.map { rules[$0]?.comment } == ["Orders of the shop", ""])
    }
}

/// Serialized and named for the same reason as `SQLServerForeignKeyConstraintTests`.
@Suite("Rules of a table on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerTableRulesTests {
    private static let database = "bd_rules"

    private func ref(_ name: String) -> TableRef { TableRef(database: "dbo", name: name) }

    private func connect(_ server: TestServer, as user: String? = nil, password: String? = nil) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: user ?? server.username, password: password ?? server.password, database: user == nil ? "master" : Self.database
        ))
    }

    private func exec(_ statements: [String], on connection: SQLServerConnection) async throws {
        for sql in statements { for try await _ in connection.execute(sql) {} }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func everyRuleIsRead(server: TestServer) async throws {
        let connection = try await connect(server)
        let reader = "bd_rules_reader", password = "Rd-\(UUID().uuidString)"
        let drops = [
            "USE master",
            """
            IF DB_ID('\(Self.database)') IS NOT NULL BEGIN
                ALTER DATABASE \(Self.database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE \(Self.database);
            END
            """,
            "IF SUSER_ID('\(reader)') IS NOT NULL DROP LOGIN \(reader)",
        ]
        do {
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)", "USE \(Self.database)",
                "CREATE TABLE p (a int, b int, PRIMARY KEY (b, a))",
                """
                CREATE TABLE t (
                    id int IDENTITY(5, 2) CONSTRAINT t_key PRIMARY KEY, x varchar(20) COLLATE Latin1_General_BIN, y int, z int,
                    twice AS (y * 2) PERSISTED,
                    CONSTRAINT positive CHECK (y > 0), CONSTRAINT pair UNIQUE (y, x),
                    CONSTRAINT up FOREIGN KEY (y, z) REFERENCES p (b, a) ON DELETE CASCADE ON UPDATE SET NULL)
                """,
                "ALTER TABLE t NOCHECK CONSTRAINT positive",
                "CREATE INDEX parts ON t (y DESC, z) INCLUDE (x) WHERE z > 1",
                "EXEC sp_addextendedproperty 'MS_Description', N'it''s', 'SCHEMA', 'dbo', 'TABLE', 't', 'COLUMN', 'x'",
                "CREATE VIEW v AS SELECT id FROM t",
                "CREATE PARTITION FUNCTION years (int) AS RANGE RIGHT FOR VALUES (2025, 2026)",
                "CREATE PARTITION SCHEME by_year AS PARTITION years ALL TO ([PRIMARY])",
                "CREATE TABLE heap (at int, id int) ON by_year (at)",
                "CREATE TABLE keyed (id int, at int, PRIMARY KEY (id, at) ON by_year (at))",
                // Only its index is divided.
                "CREATE TABLE plain (id int, at int)", "CREATE INDEX plain_at ON plain (at) ON by_year (at)",
                "CREATE LOGIN \(reader) WITH PASSWORD = '\(password)'", "CREATE USER \(reader) FOR LOGIN \(reader)",
                "GRANT SELECT ON SCHEMA::dbo TO \(reader)",
            ], on: connection)
            let introspector = try #require(connection.introspector as? any TableRulesReading)
            let all = try await introspector.tableRules([ref("t"), ref("v"), ref("p"), ref("gone")])
            #expect(Set(all.keys) == Set(["t", "v", "p"].map(ref)))
            #expect(all[ref("v")]?.viewText?.contains("SELECT id FROM t") == true)

            let divided = try await introspector.tableRules([ref("heap"), ref("keyed"), ref("plain")])
            #expect(divided[ref("heap")]?.options == ["ON [by_year] ([at])"] && divided[ref("keyed")]?.options == ["ON [by_year] ([at])"])
            #expect(divided[ref("plain")]?.options == nil && all[ref("t")]?.options == nil)
            #expect(all[ref("t")]?.tableKind == .ordinary && all[ref("v")]?.tableKind == nil)

            let table = try #require(all[ref("t")])
            let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
            #expect(Set(columns.keys) == ["id", "x", "twice"])
            #expect(columns["id"]?.identity == "IDENTITY(5, 2)")
            #expect(columns["x"]?.collation == "Latin1_General_BIN" && columns["x"]?.comment == "it's")
            #expect(columns["twice"]?.expression == "([y]*(2))" && columns["twice"]?.generation == .stored)

            let constraints = Dictionary(uniqueKeysWithValues: table.constraints.map { ($0.name ?? "", $0) })
            #expect(Set(constraints.keys) == ["t_key", "positive", "pair"] && table.systemNames == [])
            // `p` has a primary key without a name.
            let made = try #require(all[ref("p")]?.constraints.first?.name)
            #expect(all[ref("p")]?.systemNames == [made])
            #expect(constraints["pair"]?.columns == ["y", "x"] && constraints["t_key"]?.kind == .primaryKey)
            #expect(constraints["positive"]?.definition == "([y]>(0))" && constraints["positive"]?.isEnforced == false)

            let index = try #require(table.indexes.first { $0.name == "parts" })
            #expect(index.method == "NONCLUSTERED" && index.included == ["x"] && index.filter == "([z]>(1))")
            #expect(index.parts == [.init("y", options: "DESC"), .init("z")])

            let key = try #require(table.foreignKeys.first)
            #expect(key.name == "up" && key.columns == ["y", "z"] && key.referencedColumns == ["b", "a"])
            #expect(key.onDelete == "CASCADE" && key.onUpdate == "SET NULL")

            let typed = try await #require(connection.introspector as? any ColumnTypeReading).columnTypes(of: [ref("t"), ref("v"), ref("gone")])
            #expect(Set(typed.keys) == [ref("t"), ref("v")])
            #expect(typed[ref("t")]?.map(\.name) == ["id", "x", "y", "z", "twice"])
            #expect(typed[ref("t")]?.map(\.exactType) == [nil, "varchar(20)", nil, nil, nil])
            #expect(typed[ref("v")]?.map(\.name) == ["id"])

            // SELECT alone shows the tables and hides the definitions.
            let limited = try await connect(server, as: reader, password: password)
            let hidden = try await #require(limited.introspector as? any TableRulesReading).tableRules([ref("t"), ref("v")])
            let theirs = try await #require(limited.introspector as? any CatalogFactsReading).catalogFacts(scope: .allUserSchemas)
            await limited.close()
            let own = try await #require(connection.introspector as? any CatalogFactsReading).catalogFacts(scope: .allUserSchemas)
            #expect(own.seesEverything && !theirs.seesEverything && own.collation?.isEmpty == false)
            #expect(own.database == Self.database && theirs.database == own.database)
            #expect(hidden[ref("v")]?.viewText == nil && hidden[ref("v")]?.unknown == ["view_text"])
            let twice = hidden[ref("t")]?.columns.first { $0.name == "twice" }
            #expect(twice?.expression == nil && twice?.unknown == ["expression"])
            let filtered = hidden[ref("t")]?.indexes.first { $0.name == "parts" }
            #expect(filtered?.filter == nil && filtered?.unknown == ["filter"])
        } catch {
            try? await exec(drops, on: connection)
            await connection.close()
            throw error
        }
        try await exec(drops, on: connection)
        await connection.close()
    }

    /// The history of a table with periods came with SQL Server 2016.
    @Test(arguments: TestServer.sqlServerFamily)
    func theKindOfATableIsRead(server: TestServer) async throws {
        let connection = try await connect(server)
        guard let version = connection.version, version >= 13 else { return await connection.close() }
        let drops = [
            "IF OBJECT_ID('dbo.bd_kind') IS NOT NULL ALTER TABLE dbo.bd_kind SET (SYSTEM_VERSIONING = OFF)",
            "DROP TABLE IF EXISTS dbo.bd_kind, dbo.bd_kind_past",
        ]
        do {
            try await exec(drops + [
                """
                CREATE TABLE dbo.bd_kind (
                    id int PRIMARY KEY, since datetime2 GENERATED ALWAYS AS ROW START, until datetime2 GENERATED ALWAYS AS ROW END,
                    PERIOD FOR SYSTEM_TIME (since, until)
                ) WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dbo.bd_kind_past))
                """,
            ], on: connection)
            let refs = [ref("bd_kind"), ref("bd_kind_past")]
            let rules = try await #require(connection.introspector as? any TableRulesReading).tableRules(refs)
            #expect(refs.map { rules[$0]?.tableKind } == [.ordinary, .history])
        } catch {
            try? await exec(drops, on: connection)
            await connection.close()
            throw error
        }
        try await exec(drops, on: connection)
        await connection.close()
    }

    /// The type came with SQL Server 2025.
    @Test(arguments: TestServer.sqlServerFamily.filter { $0.label == "BERRYDB_TEST_MSSQL2025" })
    func theDimensionsOfAVectorAreRead(server: TestServer) async throws {
        let connection = try await connect(server)
        let drops = ["DROP TABLE IF EXISTS bd_rules_vector"]
        do {
            try await exec(drops + ["CREATE TABLE bd_rules_vector (id int, small vector(3), large vector(768))"], on: connection)
            let table = ref("bd_rules_vector")
            let one = try await connection.introspector.tableDetail(table).columns
            let many = try #require(try await connection.introspector.tableDetails([table]).first).columns
            #expect(one.map(\.exactType) == ["int", "vector(3)", "vector(768)"] && one == many)
            #expect(one.map(\.declaredType) == ["int", "vector", "vector"])
            let typed = try await #require(connection.introspector as? any ColumnTypeReading).columnTypes(of: [table])
            #expect(typed[table]?.map(\.exactType) == [nil, "vector(3)", "vector(768)"])
        } catch {
            try? await exec(drops, on: connection)
            await connection.close()
            throw error
        }
        try await exec(drops, on: connection)
        await connection.close()
    }
}
