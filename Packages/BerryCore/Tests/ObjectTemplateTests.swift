import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Templates and names of objects")
struct ObjectTemplateTests {
    private static let kinds: [SchemaObjectKind] = [.view, .function, .procedure, .trigger]

    @Test func anEngineOffersWhatItHas() {
        func offered(_ driver: DriverID?) -> [SchemaObjectKind] {
            Self.kinds.filter { ObjectTemplate.sql(for: $0, driver: driver) != nil }
        }
        for driver in [DriverID.postgres, .mysql, .sqlserver] { #expect(offered(driver) == Self.kinds) }
        for driver in [DriverID.sqlite, .libsql] { #expect(offered(driver) == [.view, .trigger]) }
        for driver in [DriverID.dynamodb, .mongodb, .redis, nil] { #expect(offered(driver).isEmpty) }
    }

    /// Each one is what an editor sends, whole, and named in a confirmation.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql], kinds)
    func aTemplateIsAStatementForEachObject(driver: DriverID, kind: SchemaObjectKind) throws {
        guard let sql = ObjectTemplate.sql(for: kind, driver: driver) else { return }
        let statements = try StatementSplitter.split(sql, driver: driver).map(\.sql)
        #expect(statements.count == (driver == .postgres && kind == .trigger ? 2 : 1))
        #expect(statements.allSatisfy { !$0.contains("DELIMITER") })
        for statement in statements {
            let limited = QueryService.limited(statement, dialect: SQLiteDialect(), driver: driver, limit: 1_000)
            #expect(limited.sql == statement && limited.addedLimit == nil)
        }
        let object = try #require(statements.last.flatMap { CreatedObject($0, driver: driver) })
        #expect(object.name.hasPrefix(kind.rawValue.uppercased()) && object.name.hasSuffix("new_\(kind.rawValue)"))
    }

    @Test func theTemplatesOfSQLiteRun() async throws {
        let path = NSTemporaryDirectory() + "berry-templates-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try await SQLiteDriver().connect(.sqlite(path: path, name: "Templates"))
        let templates = Self.kinds.compactMap { ObjectTemplate.sql(for: $0, driver: .sqlite) }
        for sql in ["CREATE TABLE table_name (id INTEGER)"] + templates + ["INSERT INTO table_name VALUES (1)"] {
            for try await _ in connection.execute(sql) {}
        }
        await connection.close()
    }

    @Test(arguments: [
        ("CREATE TABLE IF NOT EXISTS shop.orders (id int)", "TABLE shop.orders"),
        ("CREATE DEFINER=`a`@`%` TRIGGER `t` BEFORE INSERT ON b FOR EACH ROW SET @a = 1", "TRIGGER `t`"),
        ("CREATE UNIQUE INDEX i ON t (a)", "INDEX i"),
        ("CREATE ALGORITHM = MERGE DEFINER = CURRENT_USER SQL SECURITY INVOKER VIEW v AS SELECT 1", "VIEW v"),
        ("CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 1", "EVENT e"),
    ])
    func anObjectIsNamedAsItIsWritten(sql: String, name: String) {
        #expect(CreatedObject(sql, driver: .mysql)?.name == name)
    }

    @Test func otherStatementsNameNoObject() {
        for sql in ["SELECT 1", "CREATE", "CREATE USER a", "INSERT INTO t VALUES (1)", ""] {
            #expect(CreatedObject(sql, driver: .postgres) == nil)
        }
        #expect(CreatedObject("create or alter proc dbo.[a b] as select 1", driver: .sqlserver)?.name == "PROCEDURE dbo.[a b]")
        #expect(CreatedObject("CREATE PROC dbo.load#1@a# AS SELECT 1", driver: .sqlserver)?.name == "PROCEDURE dbo.load#1@a#")
        #expect(CreatedObject("CREATE PROC load @day int AS SELECT 1", driver: .sqlserver)?.name == "PROCEDURE load")
        // The kind is not that of what is created or changed, or has no name.
        for sql in [
            "CREATE PUBLICATION p FOR TABLE t", "ALTER ROLE bob IN DATABASE sales SET x = 1", "ALTER EXTENSION x ADD TABLE t",
            "CREATE INDEX ON t (a)", "CREATE SCHEMA AUTHORIZATION joe", "ALTER DEFAULT PRIVILEGES IN SCHEMA s GRANT SELECT ON TABLES TO u",
        ] {
            #expect(CreatedObject(sql, driver: .postgres) == nil, "\(sql)")
        }
        #expect(CreatedObject("ALTER INDEX ALL ON t REBUILD", driver: .sqlserver) == nil)
        #expect(CreatedObject("ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1", driver: .sqlserver) == nil)
        for sql in [
            "CREATE XML SCHEMA COLLECTION dbo.x AS N'<a/>'", "CREATE DATABASE AUDIT SPECIFICATION x FOR SERVER AUDIT y",
            "CREATE DATABASE ENCRYPTION KEY WITH ALGORITHM = AES_256", "CREATE EVENT SESSION s ON SERVER",
        ] {
            #expect(CreatedObject(sql, driver: .sqlserver) == nil, "\(sql)")
        }
        #expect(CreatedObject("CREATE DATABASE audit", driver: .sqlserver)?.name == "DATABASE audit")
        #expect(CreatedObject("CREATE SCHEMA collection", driver: .sqlserver)?.name == "SCHEMA collection")
        #expect(CreatedObject("CREATE EVENT TRIGGER x ON ddl_command_end EXECUTE FUNCTION f()", driver: .postgres)?.name == "EVENT TRIGGER x")
        #expect(CreatedObject("CREATE MATERIALIZED VIEW IF NOT EXISTS v AS SELECT 1", driver: .postgres)?.name == "VIEW v")
        #expect(CreatedObject("ALTER TABLE ONLY t ADD a int", driver: .postgres)?.name == "TABLE t")
        #expect(CreatedObject("create or alter proc p as select 1", driver: .sqlserver)?.change == .createsOrReplaces)
    }
}
