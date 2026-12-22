import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import Testing

@testable import BerryCore

/// The statement a sidebar drop sends, per engine. The dialects are read
/// through `any SQLDialect`, as the app holds them.
@Suite("Drop statement of a sidebar object")
struct DropObjectSQLTests {
    private static let postgres: any SQLDialect = PostgresDriver.dialect
    private static let mysql: any SQLDialect = MySQLDriver.dialect
    private static let sqlServer: any SQLDialect = SQLServerDriver.dialect
    private static let sqlite: any SQLDialect = SQLiteDriver.dialect
    private static let libSQL: any SQLDialect = LibSQLDriver.dialect
    private static let dynamoDB: any SQLDialect = DynamoDBDriver.dialect

    private static let allKinds: [SchemaObjectKind] = [.table, .view, .function, .procedure, .trigger, .index]

    /// The kinds for which `dialect` writes a statement for an object in
    /// `schema`.
    private static func droppable(_ dialect: any SQLDialect, schema: String?) -> [SchemaObjectKind] {
        allKinds.filter { dialect.dropObjectSQL(kind: $0, ref: TableRef(database: schema, name: "o")) != nil }
    }

    @Test func postgresMixedCaseNameIsQuotedAndQualified() {
        #expect(Self.postgres.dropObjectSQL(kind: .table, ref: TableRef(database: "sales", name: "Orders"))
            == #"DROP TABLE "sales"."Orders";"#)
        #expect(Self.postgres.dropObjectSQL(kind: .view, ref: TableRef(database: "Sales", name: "open \"orders\""))
            == #"DROP VIEW "Sales"."open ""orders""";"#)
        #expect(Self.postgres.dropObjectSQL(kind: .index, ref: TableRef(database: "sales", name: "Orders_idx"))
            == #"DROP INDEX "sales"."Orders_idx";"#)
    }

    /// A name that closes its own bracket and goes on with a statement stays
    /// one name, in one statement that the write guard reads as one drop.
    @Test(arguments: ["a;DROP TABLE dbo.victim", "a]; DROP TABLE dbo.victim; --"])
    func sqlServerBracketNameCannotSpliceStatement(name: String) throws {
        let sql = try #require(Self.sqlServer.dropObjectSQL(kind: .table, ref: TableRef(database: "dbo", name: name)))
        #expect(sql == "DROP TABLE [dbo].[\(name.replacingOccurrences(of: "]", with: "]]"))];")

        let operations = DangerGuard.classify(sql, driver: .sqlserver)
        #expect(operations.map(\.effect) == [.schemaDrop(.drop)])
    }

    @Test func mysqlIndexWithoutTableIsUnavailable() {
        #expect(Self.mysql.dropObjectSQL(kind: .index, ref: TableRef(database: "shop", name: "idx")) == nil)
        #expect(Self.sqlServer.dropObjectSQL(kind: .index, ref: TableRef(database: "dbo", name: "idx")) == nil)
    }

    @Test func postgresTriggerWithoutTableIsUnavailable() {
        #expect(Self.postgres.dropObjectSQL(kind: .trigger, ref: TableRef(database: "sales", name: "audit")) == nil)
    }

    /// The sidebar holds a routine as `name(arguments)`, text for reading
    /// that is not a signature.
    @Test func postgresRoutinesAreUnavailable() {
        for kind in [SchemaObjectKind.function, .procedure] {
            #expect(Self.postgres.dropObjectSQL(kind: kind, ref: TableRef(database: "sales", name: "total(a integer)")) == nil)
        }
    }

    /// Trigger names are unique in a schema on MySQL and SQL Server, and
    /// neither names the table in `DROP TRIGGER`.
    @Test func mysqlAndSQLServerNameTriggersAndRoutinesByTheirSchema() {
        let ref = TableRef(database: "Shop", name: "x`]y")
        for (kind, keyword) in [(SchemaObjectKind.trigger, "TRIGGER"), (.function, "FUNCTION"), (.procedure, "PROCEDURE")] {
            #expect(Self.mysql.dropObjectSQL(kind: kind, ref: ref) == "DROP \(keyword) `Shop`.`x``]y`;")
            #expect(Self.sqlServer.dropObjectSQL(kind: kind, ref: ref) == "DROP \(keyword) [Shop].[x`]]y];")
        }
    }

    /// SQLite looks for a bare name in the temporary schema first, so the
    /// schema the sidebar lists is written although the object carries none.
    @Test func sqliteNamesTheMainSchema() {
        for dialect in [Self.sqlite, Self.libSQL] {
            #expect(dialect.dropObjectSQL(kind: .table, ref: TableRef(name: "my \"t\"")) == #"DROP TABLE "main"."my ""t""";"#)
            #expect(dialect.dropObjectSQL(kind: .trigger, ref: TableRef(name: "t")) == #"DROP TRIGGER "main"."t";"#)
            #expect(dialect.dropObjectSQL(kind: .index, ref: TableRef(database: "aux", name: "t")) == #"DROP INDEX "aux"."t";"#)
        }
    }

    @Test func eachEngineDropsOnlyTheKindsItCanName() {
        #expect(Self.droppable(Self.postgres, schema: "s") == [.table, .view, .index])
        #expect(Self.droppable(Self.mysql, schema: "s") == [.table, .view, .function, .procedure, .trigger])
        #expect(Self.droppable(Self.sqlServer, schema: "s") == [.table, .view, .function, .procedure, .trigger])
        #expect(Self.droppable(Self.sqlite, schema: nil) == [.table, .view, .trigger, .index])
        #expect(Self.droppable(Self.libSQL, schema: nil) == [.table, .view, .trigger, .index])
        #expect(Self.droppable(Self.dynamoDB, schema: nil) == [])
    }

    /// Without the schema the server picks one from the session's search
    /// path or current database.
    @Test func anUnknownSchemaIsUnavailable() {
        for dialect in [Self.postgres, Self.mysql, Self.sqlServer] {
            #expect(Self.droppable(dialect, schema: nil) == [])
        }
    }

    /// On a production connection the drop asks for the object's own name.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite])
    func theGuardAsksForTheObjectName(driver: DriverID) throws {
        let dialects: [DriverID: any SQLDialect] = [
            .postgres: Self.postgres, .mysql: Self.mysql, .sqlserver: Self.sqlServer, .sqlite: Self.sqlite,
        ]
        let dialect = try #require(dialects[driver])
        let sql = try #require(dialect.dropObjectSQL(kind: .table, ref: TableRef(database: "sales", name: "Orders")))
        let operations = DangerGuard.classify(sql, driver: driver)
        #expect(operations.map(\.effect) == [.schemaDrop(.drop)])
        let name = try #require(operations.first?.typedName)
        #expect(name.contains("Orders"))
    }
}
