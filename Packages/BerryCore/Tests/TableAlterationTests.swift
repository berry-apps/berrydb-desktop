import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The statements an edited table design becomes on each engine, and running
/// them. `DesignEditDiffTests` covers which changes an edit is.
@Suite("TableAlteration")
struct TableAlterationTests {
    private let dialect = TestSQLDialect()

    private func base() -> TableDesign {
        TableDesign(
            name: "users",
            columns: [
                ColumnDesign(name: "id", type: "integer", isNullable: false, isPrimaryKey: true, defaultValue: nil),
                ColumnDesign(name: "email", type: "text", isNullable: false, isPrimaryKey: false, defaultValue: nil),
            ],
            indexes: [IndexDesign(name: "idx_email", columns: ["email"], isUnique: true)],
            foreignKeys: []
        )
    }

    /// The statements for `edit` applied to a copy of `original`.
    private func statements(
        _ original: TableDesign, driver: DriverID, dialect: (any SQLDialect)? = nil, _ edit: (inout TableDesign) -> Void
    ) throws -> [String] {
        var edited = original
        edit(&edited)
        return try TableAlteration(original: original, edited: edited, driver: driver)
            .statements(dialect: dialect ?? driver.testDialect)
    }

    @Test func addAndDropColumn() throws {
        let sqls = try statements(base(), driver: .postgres) { design in
            design.columns.removeAll { $0.name == "email" }
            design.indexes = []
            design.columns.append(ColumnDesign(name: "age", type: "integer", defaultValue: "0"))
        }
        #expect(sqls == [
            #"ALTER TABLE "users" DROP COLUMN "email""#,
            #"ALTER TABLE "users" ADD COLUMN "age" integer DEFAULT 0"#,
        ])
    }

    @Test func indexAddAndDropPerDialect() throws {
        func swapIndex(_ design: inout TableDesign) {
            design.indexes = [IndexDesign(name: "idx_new", columns: ["id"], isUnique: false)]
        }
        #expect(try statements(base(), driver: .postgres, swapIndex) == [
            #"DROP INDEX "idx_email""#, #"CREATE INDEX "idx_new" ON "users" ("id")"#,
        ])
        #expect(try statements(base(), driver: .sqlserver, swapIndex) == [
            "DROP INDEX [idx_email] ON [users]", "CREATE INDEX [idx_new] ON [users] ([id])",
        ])
        #expect(try statements(base(), driver: .mysql, swapIndex) == [
            "ALTER TABLE `users`\n  DROP INDEX `idx_email`,\n  ADD INDEX `idx_new` (`id`)",
        ])
    }

    @Test func noChangesNoStatements() throws {
        let original = base()
        let alteration = TableAlteration(original: original, edited: original, driver: .postgres)
        #expect(try alteration.statements(dialect: dialect).isEmpty)
        #expect(alteration.plan == SchemaChangePlan())
    }

    /// T-SQL rejects the ADD COLUMN keyword pair ("Incorrect syntax near
    /// 'COLUMN'").
    @Test func addColumnOmitsTheColumnKeywordOnSQLServer() throws {
        let sqls = try statements(base(), driver: .sqlserver) { design in
            design.columns.append(ColumnDesign(name: "age", type: "int", defaultValue: "0"))
        }
        #expect(sqls == ["ALTER TABLE [users] ADD [age] int DEFAULT 0"])
    }

    // MARK: Renames

    @Test(arguments: [
        (DriverID.postgres, #"ALTER TABLE "sales"."users" RENAME COLUMN "email" TO "contact""#),
        (.mysql, "ALTER TABLE `sales`.`users` RENAME COLUMN `email` TO `contact`"),
        (.sqlite, #"ALTER TABLE "users" RENAME COLUMN "email" TO "contact""#),
        (.libsql, #"ALTER TABLE "users" RENAME COLUMN "email" TO "contact""#),
        (.sqlserver, "EXEC sp_rename N'[sales].[users].[email]', N'contact', N'COLUMN'"),
    ])
    func renameColumnEmitsNativeRenamePerEngine(driver: DriverID, expected: String) throws {
        var original = base()
        if driver != .sqlite, driver != .libsql { original.database = "sales" }
        // SQLite looks at views and triggers only with this setting off.
        let first = driver == .sqlite ? ["PRAGMA legacy_alter_table = OFF"] : []
        #expect(try statements(original, driver: driver) { $0.columns[1].name = "contact" } == first + [expected])
    }

    @Test(arguments: [
        (DriverID.postgres, #"ALTER INDEX "sales"."idx_email" RENAME TO "idx_contact""#),
        (.mysql, "ALTER TABLE `sales`.`users` RENAME INDEX `idx_email` TO `idx_contact`"),
        (.sqlserver, "EXEC sp_rename N'[sales].[users].[idx_email]', N'idx_contact', N'INDEX'"),
    ])
    func indexRenameEmitsNativeRename(driver: DriverID, expected: String) throws {
        var original = base()
        original.database = "sales"
        #expect(try statements(original, driver: driver) { $0.indexes[0].name = "idx_contact" } == [expected])
    }

    /// Each part of the path is quoted, so its dots, brackets and quotes
    /// stay part of the name. The new name is taken as it is.
    @Test func sqlServerRenameQuotesDottedNames() throws {
        let original = TableDesign(name: "order.lines]x", database: "sales", columns: [ColumnDesign(name: "it's.a", type: "int")])
        let sqls = try statements(original, driver: .sqlserver) { $0.columns[0].name = "b.c]'d" }
        #expect(sqls == ["EXEC sp_rename N'[sales].[order.lines]]x].[it''s.a]', N'b.c]''d', N'COLUMN'"])
    }

    /// The new names are free by the time each rename runs.
    @Test func chainedRenamesRunInAnOrderThatWorks() throws {
        let original = TableDesign(name: "t", columns: ["a", "b", "c"].map { ColumnDesign(name: $0, type: "int") })
        let sqls = try statements(original, driver: .postgres) { design in
            design.columns[0].name = "b"
            design.columns[1].name = "c"
            design.columns[2].name = "d"
        }
        #expect(sqls == [
            #"ALTER TABLE "t" RENAME COLUMN "c" TO "d""#,
            #"ALTER TABLE "t" RENAME COLUMN "b" TO "c""#,
            #"ALTER TABLE "t" RENAME COLUMN "a" TO "b""#,
        ])
    }

    @Test func mysqlCyclicRenameInSingleAlter() throws {
        let original = TableDesign(name: "t", columns: ["a", "b"].map { ColumnDesign(name: $0, type: "int") })
        let sqls = try statements(original, driver: .mysql) { design in
            design.columns[0].name = "b"
            design.columns[1].name = "a"
        }
        #expect(sqls == ["ALTER TABLE `t`\n  RENAME COLUMN `a` TO `b`,\n  RENAME COLUMN `b` TO `a`"])
    }

    // MARK: Order, schemas and risks

    @Test func redefinedIndexEmitsDropThenCreate() throws {
        let original = base()
        var edited = original
        edited.indexes[0].isUnique = false
        let planned = try TableAlteration(original: original, edited: edited, driver: .postgres)
            .plannedStatements(dialect: PostgresDialect())
        #expect(planned == [
            PlannedStatement(sql: #"DROP INDEX "idx_email""#, risks: [.indexRebuild]),
            PlannedStatement(sql: #"CREATE INDEX "idx_email" ON "users" ("email")"#),
        ])
    }

    @Test func postgresDropIndexIsSchemaQualified() throws {
        var original = base()
        original.database = "sales"
        #expect(try statements(original, driver: .postgres) { $0.indexes = [] } == [#"DROP INDEX "sales"."idx_email""#])
    }

    /// The referenced table is in the schema of the table being edited
    /// unless the key names another one.
    @Test(arguments: [(String?.none, "sales"), ("crm", "crm")])
    func foreignKeyReferencesCarrySchema(referencedSchema: String?, expected: String) throws {
        var original = base()
        original.database = "sales"
        let sqls = try statements(original, driver: .postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(
                column: "email", referencedSchema: referencedSchema, referencedTable: "orgs", referencedColumn: "id",
                onDelete: .cascade
            )]
        }
        #expect(sqls == [
            #"ALTER TABLE "sales"."users" ADD FOREIGN KEY ("email") REFERENCES "\#(expected)"."orgs" ("id") ON DELETE CASCADE"#,
        ])
    }

    @Test(arguments: [DriverID.sqlite, .libsql, .sqlserver])
    func dropIndexPrecedesDropColumn(driver: DriverID) throws {
        let sqls = try statements(base(), driver: driver) { design in
            design.columns.remove(at: 1)
            design.indexes = []
        }
        #expect(sqls.count == (driver == .sqlite ? 3 : 2))
        #expect(driver != .sqlite || sqls[1] == "PRAGMA legacy_alter_table = OFF")
        #expect(sqls.first?.hasPrefix("DROP INDEX") == true)
        #expect(sqls.last?.contains("DROP COLUMN") == true)
    }

    @Test func mysqlEmitsSingleAlterTable() throws {
        let original = base()
        var edited = original
        edited.columns.remove(at: 1)
        edited.indexes = [IndexDesign(name: "idx_age", columns: ["age"], isUnique: true)]
        edited.columns.append(ColumnDesign(name: "age", type: "int", isNullable: false))
        edited.foreignKeys = [ForeignKeyDesign(column: "age", referencedTable: "ages", referencedColumn: "id")]
        let planned = try TableAlteration(original: original, edited: edited, driver: .mysql)
            .plannedStatements(dialect: MySQLDialect())
        #expect(planned == [PlannedStatement(
            sql: """
            ALTER TABLE `users`
              DROP INDEX `idx_email`,
              DROP COLUMN `email`,
              ADD COLUMN `age` int NOT NULL,
              ADD UNIQUE INDEX `idx_age` (`age`),
              ADD FOREIGN KEY (`age`) REFERENCES `ages` (`id`)
            """,
            risks: [.dataLoss(column: "email")]
        )])
    }

    /// Two tables take two statements, and MySQL commits the first before
    /// the second runs.
    @Test func statementsMySQLCannotUndoTogetherSaySo() throws {
        let plan = SchemaChangePlan(changes: ["a", "b"].map {
            .renameColumn(TableRef(name: $0), from: "x", to: "y")
        })
        let mysql = try #require(DriverID.mysql.schemaChangeEmitter).statements(for: plan, dialect: MySQLDialect())
        #expect(mysql.map(\.risks) == [[.nonTransactional], [.nonTransactional]])
        let postgres = try #require(DriverID.postgres.schemaChangeEmitter).statements(for: plan, dialect: PostgresDialect())
        #expect(postgres.map(\.risks) == [[], []])
    }

    /// A change that would come out different from what was asked is an
    /// error, not a statement without the missing part.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .sqlserver])
    func inexpressibleChangesThrow(driver: DriverID) throws {
        let emitter = try #require(driver.schemaChangeEmitter)
        let table = TableRef(name: "t")
        for change in [
            SchemaChange.addColumn(table, ColumnSpec(name: "a", type: "int", isPrimaryKey: true)),
            .dropForeignKey(table, ForeignKeySpec(column: "a", referencedTable: "u", referencedColumn: "id")),
        ] {
            #expect(throws: SchemaChangeNotExpressible(change: change)) {
                try emitter.statements(for: SchemaChangePlan(changes: [change]), dialect: driver.testDialect)
            }
        }
    }

    /// Adding the new name and dropping the old one would empty the column.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql, .sqlserver])
    func renameNeverEmitsDropColumn(driver: DriverID) throws {
        let original = base()
        var edited = original
        edited.columns[1].name = "contact"

        let sqls = try TableAlteration(original: original, edited: edited, driver: driver)
            .statements(dialect: driver.testDialect)

        #expect(!sqls.isEmpty)
        #expect(!sqls.contains { $0.contains("DROP") || $0.contains("ADD") })
    }

    /// Built again from its columns, the index would lose the filter.
    @Test func aFilterAddedMeanwhileIsNoticed() async throws {
        let connection = try await SQLiteDriver().connect(.sqlite(path: ":memory:"))
        func run(_ sql: String) async throws { for try await _ in connection.execute(sql) {} }
        try await run("CREATE TABLE t (a INT, b INT)")
        try await run("CREATE INDEX i ON t (a)")
        let before = try await TableDesign.load(TableRef(name: "t"), from: connection.introspector)
        try await run("DROP INDEX i")
        try await run("CREATE INDEX i ON t (a) WHERE b IS NOT NULL")
        let after = try await TableDesign.load(TableRef(name: "t"), from: connection.introspector)
        await connection.close()
        #expect(!before.hasSameDefinition(as: after))
        var edited = after
        edited.indexes[0].columns.append("b")
        #expect(DesignEditDiff.plan(original: after, edited: edited, driver: .sqlite).blocked.count == 1)
    }

    // MARK: Apply

    private static let users = TableDetail(
        ref: TableRef(name: "users"),
        columns: [
            ColumnInfo(name: "id", declaredType: "integer", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: "email", declaredType: "text", isNullable: false, defaultValue: nil, isPrimaryKey: false),
        ],
        indexes: [IndexInfo(name: "idx_email", isUnique: true, columns: ["email"])], foreignKeys: []
    )

    /// Applies `edit` to the table `users`. `connection` answers what the
    /// table looks like by the time the statements are about to run.
    private func apply(
        driver: DriverID, connection: RecordedConnection, _ edit: (inout TableDesign) -> Void
    ) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: driver.testDialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let original = TableDesign(detail: Self.users)
        var edited = original
        edit(&edited)
        try await TableAlteration(original: original, edited: edited, driver: driver).apply(on: session)
    }

    private func addTwoColumns(_ design: inout TableDesign) {
        for name in ["first", "second"] { design.columns.append(ColumnDesign(name: name, type: "int")) }
    }

    /// One ALTER TABLE holds both columns, so a refusal leaves neither and
    /// no statement of a transaction that could not undo it is sent.
    @Test func mysqlFailureLeavesNothingApplied() async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.mysql), .fails("second")], tableDetail: Self.users
        )

        await #expect(throws: DriverError.self) {
            try await self.apply(driver: .mysql, connection: connection, self.addTwoColumns)
        }

        #expect(connection.statementsWithoutProbe.count == 1)
        #expect(connection.statementsWithoutProbe.first?.hasPrefix("ALTER TABLE") == true)
    }

    /// A server that does not look at views and triggers would leave broken
    /// ones behind without a word. The setting cannot be changed there.
    @Test(arguments: [1, 0, nil] as [Int64?])
    func libSQLChangesNoColumnWhileOthersAreUnchecked(legacyAlter: Int64?) async throws {
        var replies: [RecordedConnection.Reply] = [
            .rows("SELECT type || ' ' || name", columns: ["object"], rows: [[.text("view v")], [.text("trigger tr")]]),
        ]
        if let legacyAlter {
            replies.append(.rows("PRAGMA legacy_alter_table", columns: ["legacy_alter_table"], rows: [[.int(legacyAlter)]]))
        }
        let connection = RecordedConnection(matching: .contains, replies: replies, tableDetail: Self.users)
        var refused: UncheckedObjectsError?
        do {
            try await apply(driver: .libsql, connection: connection) { $0.columns[1].name = "contact" }
        } catch let error as UncheckedObjectsError {
            refused = error
        }
        #expect(refused == (legacyAlter == 0 ? nil : UncheckedObjectsError(objects: ["view v", "trigger tr"])))
        let statements = connection.statementsWithoutProbe
        #expect(statements.contains { $0.hasPrefix("ALTER TABLE") } == (legacyAlter == 0))
        #expect(!statements.contains { $0.contains("legacy_alter_table =") })

        // A new column takes nothing away.
        let other = RecordedConnection(matching: .contains, replies: replies, tableDetail: Self.users)
        try await apply(driver: .libsql, connection: other, addTwoColumns)
        #expect(!other.statementsWithoutProbe.contains { $0.contains("legacy_alter_table") })
    }

    /// PostgreSQL undoes both, so the server's own error is enough.
    @Test func postgresFailureRollsBackTheWholeAlteration() async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres), .fails("second")], tableDetail: Self.users
        )

        await #expect(throws: DriverError.self) {
            try await self.apply(driver: .postgres, connection: connection, self.addTwoColumns)
        }

        #expect(connection.statementsWithoutProbe.first == "BEGIN")
        #expect(connection.statementsWithoutProbe.last == "ROLLBACK")
    }

    /// Another client added a column after the designer opened.
    @Test func staleOriginalIsRefused() async throws {
        let extra = ColumnInfo(name: "note", declaredType: "text", isNullable: true, defaultValue: nil, isPrimaryKey: false)
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)], tableDetail: TableDetail(
            ref: Self.users.ref, columns: Self.users.columns + [extra], indexes: Self.users.indexes, foreignKeys: []
        ))

        await #expect(throws: TableChangedError.self) {
            try await self.apply(driver: .postgres, connection: connection, self.addTwoColumns)
        }

        #expect(connection.statementsWithoutProbe == ["BEGIN", "ROLLBACK"])
    }

    /// The new columns could be added, but the table would then not have the
    /// type shown on screen.
    @Test func aBlockedEditStopsTheOthers() async throws {
        let connection = RecordedConnection(matching: .contains, tableDetail: Self.users)

        let error = try await #require(throws: BlockedEditsError.self) {
            try await self.apply(driver: .postgres, connection: connection) { design in
                self.addTwoColumns(&design)
                design.columns[1].type = "varchar(255)"
            }
        }

        #expect(error.edits.map(\.reason) == [.columnUnreadable])
        #expect(connection.statements.isEmpty)
    }
}
