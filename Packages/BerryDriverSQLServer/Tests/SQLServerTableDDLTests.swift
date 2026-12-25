import BerryDriverKit
import Testing

@testable import BerryDriverSQLServer

/// The statements made from catalog rows. What the server accepts is
/// covered by the backup round trip.
@Suite("SQL Server table DDL")
struct SQLServerTableDDLTests {
    private static func orders() -> SQLServerCatalog {
        var catalog = SQLServerCatalog()
        catalog.objects = [
            .init(id: 1, schema: "dbo", name: "a_orders", type: "U"), .init(id: 2, schema: "dbo", name: "customers", type: "U"),
        ]
        catalog.columns = [
            .init(object: 1, number: 1, name: "id", type: "int", baseType: "int", isNullable: false, identity: "100, 10"),
            .init(object: 1, number: 2, name: "customer_id", type: "int", baseType: "int"),
            .init(object: 1, number: 3, name: "price", type: "money", baseType: "money", defaultName: "df_price", defaultValue: "((0))"),
            .init(object: 1, number: 4, name: "doubled", type: "money", baseType: "money", computed: "([price]*(2))", isPersisted: true),
            .init(object: 1, number: 5, name: "version", type: "timestamp", baseType: "timestamp", isNullable: false),
            .init(object: 2, number: 1, name: "id", type: "int", baseType: "int", isNullable: false),
        ]
        catalog.indexes = [
            .init(object: 1, name: "PK__a_orders__3213E83F", type: 1, isUnique: true, constraintType: "PK", isSystemNamed: true, columns: [.init(name: "id")]),
            .init(
                object: 1, name: "by_customer", type: 2, filter: "([price]>(0))", options: ["FILLFACTOR = 80"],
                columns: [.init(name: "customer_id", isDescending: true), .init(name: "price", isIncluded: true)]
            ),
        ]
        catalog.foreignKeys = [.init(
            object: 1, name: "customer", columns: ["customer_id"], referenced: 2, referencedTable: "[dbo].[customers]",
            referencedColumns: ["id"], onDelete: "CASCADE", onUpdate: "SET NULL"
        )]
        return catalog
    }

    @Test func includesForeignKeyWithCascadeAndIncludeIndex() {
        let catalog = Self.orders()
        let text = catalog.text(of: catalog.objects[0])
        #expect(text == """
            CREATE TABLE [dbo].[a_orders] (
                [id] int IDENTITY(100, 10) NOT NULL,
                [customer_id] int NULL,
                [price] money NULL CONSTRAINT [df_price] DEFAULT ((0)),
                [doubled] AS ([price]*(2)) PERSISTED,
                [version] timestamp NOT NULL,
                PRIMARY KEY CLUSTERED ([id]),
                CONSTRAINT [customer] FOREIGN KEY ([customer_id]) REFERENCES [dbo].[customers] ([id]) ON DELETE CASCADE ON UPDATE SET NULL
            );

            CREATE NONCLUSTERED INDEX [by_customer] ON [dbo].[a_orders] ([customer_id] DESC) INCLUDE ([price]) WHERE ([price]>(0)) WITH (FILLFACTOR = 80);
            """)
    }

    /// Rows that break an untrusted key, or a disabled one, still come back.
    @Test func aKeyThatIsNotCheckedStaysSo() {
        var catalog = Self.orders()
        catalog.foreignKeys[0].isNotTrusted = true
        catalog.foreignKeys[0].isDisabled = true
        let parts = catalog.parts(of: catalog.objects[0])
        #expect(parts.foreignKeys.count == 2)
        #expect(parts.foreignKeys.first?.hasPrefix("ALTER TABLE [dbo].[a_orders] WITH NOCHECK ADD CONSTRAINT [customer]") == true)
        #expect(parts.foreignKeys.last == "ALTER TABLE [dbo].[a_orders] NOCHECK CONSTRAINT [customer]")
    }

    @Test func keysAndIndexesFollowTheRows() {
        var builder = SQLServerDumpBuilder(Self.orders())
        let dump = builder.build(of: [], wholeDatabase: true)
        #expect(dump.beforeRows.map(\.kind) == ["TABLE", "TABLE"])
        #expect(dump.afterRows.map(\.kind) == ["INDEXES", "CONSTRAINTS", "FOREIGN KEYS"])
        #expect(dump.rows.map(\.name) == ["customers", "a_orders"])
        #expect(dump.rows[1].query == "SELECT [id], [customer_id], CONVERT(decimal(19, 4), [price]) AS [price] FROM [dbo].[a_orders]")
        #expect(dump.rows[1].rules == TableInsertRules(
            generatedColumns: ["doubled", "version"], identity: .identityInsert, identityColumn: "id"
        ))
    }

    /// A computed column and a filtered index need them, a plain table none.
    @Test func statementsAloneSetOnlyWhatTheyNeed() {
        for (table, opening) in [("a_orders", [SQLServerDumpBuilder.opening]), ("customers", [])] {
            for forBackup in [true, false] {
                var builder = SQLServerDumpBuilder(Self.orders())
                let dump = builder.build(
                    of: [SchemaObject(kind: .table, name: table, database: "dbo")], wholeDatabase: false, forBackup: forBackup
                )
                #expect(dump.opening == (forBackup ? [SQLServerDumpBuilder.opening] : opening))
            }
        }
    }

    @Test(arguments: [
        ("varchar", 200, 0, 0, "varchar(200)"), ("nvarchar", 200, 0, 0, "nvarchar(100)"), ("nvarchar", -1, 0, 0, "nvarchar(max)"),
        ("decimal", 9, 12, 4, "decimal(12, 4)"), ("datetime2", 7, 23, 3, "datetime2(3)"), ("int", 4, 10, 0, "int"),
    ] as [(String, Int64, Int64, Int64, String)])
    func typesKeepTheirLength(name: String, length: Int64, precision: Int64, scale: Int64, expected: String) {
        #expect(SQLServerCatalogReader.typeText(name, length: length, precision: precision, scale: scale) == expected)
    }

    /// An encrypted module, or one the user may not read, has no text.
    @Test func aModuleWithoutADefinitionIsNamed() {
        var catalog = Self.orders()
        catalog.objects.append(.init(id: 3, schema: "dbo", name: "secret", type: "P"))
        var builder = SQLServerDumpBuilder(catalog)
        #expect(builder.build(of: [], wholeDatabase: true).leftOut == [.init(kind: "procedure", name: "dbo.secret", reason: .notFound)])
    }
}
