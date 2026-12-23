import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// ALTER TABLE diffing.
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

    @Test func addAndDropColumn() {
        var edited = base()
        edited.columns.removeAll { $0.name == "email" }
        edited.columns.append(ColumnDesign(
            name: "age", type: "integer", isNullable: true, isPrimaryKey: false, defaultValue: "0"
        ))
        let sqls = TableAlteration(original: base(), edited: edited, driver: .postgres)
            .statements(dialect: dialect)
        #expect(sqls.contains(#"ALTER TABLE "users" ADD COLUMN "age" integer DEFAULT 0"#))
        #expect(sqls.contains(#"ALTER TABLE "users" DROP COLUMN "email""#))
    }

    @Test func indexAddAndDropPerDialect() {
        var edited = base()
        edited.indexes = [IndexDesign(name: "idx_new", columns: ["id"], isUnique: false)]
        let pg = TableAlteration(original: base(), edited: edited, driver: .postgres)
            .statements(dialect: dialect)
        #expect(pg.contains(#"DROP INDEX "idx_email""#))
        #expect(pg.contains(#"CREATE INDEX "idx_new" ON "users" ("id")"#))

        let mysql = TableAlteration(original: base(), edited: edited, driver: .mysql)
            .statements(dialect: dialect)
        #expect(mysql.contains(#"ALTER TABLE "users" DROP INDEX "idx_email""#))
    }

    @Test func addForeignKeyOnlyOffSQLite() {
        var edited = base()
        edited.foreignKeys = [ForeignKeyDesign(
            column: "org_id", referencedTable: "orgs", referencedColumn: "id",
            onDelete: .cascade, onUpdate: .noAction
        )]
        let pg = TableAlteration(original: base(), edited: edited, driver: .postgres)
        #expect(pg.statements(dialect: dialect).contains(
            #"ALTER TABLE "users" ADD FOREIGN KEY ("org_id") REFERENCES "orgs" ("id") ON DELETE CASCADE"#
        ))
        let lite = TableAlteration(original: base(), edited: edited, driver: .sqlite)
        #expect(!lite.statements(dialect: dialect).contains { $0.contains("FOREIGN KEY") })
        #expect(lite.warnings.contains { $0.contains("SQLite") })
    }

    @Test func typeChangesWarnInsteadOfGuessing() {
        var edited = base()
        edited.columns[1].type = "varchar(255)"
        let alteration = TableAlteration(original: base(), edited: edited, driver: .postgres)
        #expect(alteration.statements(dialect: dialect).isEmpty)
        #expect(alteration.warnings.contains { $0.contains("email") })
    }

    @Test func noChangesNoStatements() {
        let alteration = TableAlteration(original: base(), edited: base(), driver: .postgres)
        #expect(alteration.statements(dialect: dialect).isEmpty)
        #expect(alteration.warnings.isEmpty)
    }

    /// T-SQL rejects the ADD COLUMN keyword pair outright ("Incorrect syntax
    /// near 'COLUMN'") — ADD takes no COLUMN keyword, unlike Postgres/MySQL.
    @Test func addColumnOmitsTheColumnKeywordOnSQLServer() {
        var edited = base()
        edited.columns.append(ColumnDesign(
            name: "age", type: "int", isNullable: true, isPrimaryKey: false, defaultValue: "0"
        ))
        let sqls = TableAlteration(original: base(), edited: edited, driver: .sqlserver)
            .statements(dialect: dialect)
        #expect(sqls.contains(#"ALTER TABLE "users" ADD "age" int DEFAULT 0"#))
        #expect(!sqls.contains { $0.contains("ADD COLUMN") })
    }

    /// T-SQL has no `ALTER TABLE ... DROP INDEX` clause at all — only the
    /// standalone `DROP INDEX index ON table` form works (matches
    /// IndexAdvisor.swift's own dropIndexSQL, which already groups
    /// .mysql/.sqlserver together for this exact reason, in ITS chosen
    /// statement shape — not the same shape TableAlteration's MySQL branch
    /// uses, which is why SQL Server needs its own branch here, not just
    /// joining MySQL's).
    @Test func dropIndexUsesTheStandaloneOnTableFormOnSQLServer() {
        var edited = base()
        edited.indexes = []
        let sqls = TableAlteration(original: base(), edited: edited, driver: .sqlserver)
            .statements(dialect: dialect)
        #expect(sqls.contains(#"DROP INDEX "idx_email" ON "users""#))
    }

    // MARK: - Renamed columns

    /// Plans nothing, and `apply` fails before it sends a statement, whatever
    /// else the edit holds.
    private func expectRefused(
        _ edited: TableDesign, of original: TableDesign, on driver: DriverID,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let alteration = TableAlteration(original: original, edited: edited, driver: driver)
        #expect(alteration.statements(dialect: dialect).isEmpty, sourceLocation: sourceLocation)

        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection,
            capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await #expect(throws: (any Error).self, sourceLocation: sourceLocation) {
            try await alteration.apply(on: session)
        }
        #expect(connection.statements.isEmpty, sourceLocation: sourceLocation)
    }

    @Test(arguments: DriverID.allCases)
    func aRenamedColumnIsRefused(driver: DriverID) async {
        let original = base()
        var edited = original
        edited.columns[1].name = "mail"
        await expectRefused(edited, of: original, on: driver)
    }

    @Test func aRenameByLetterCaseIsRefused() async {
        let original = base()
        var edited = original
        edited.columns[1].name = "Email"
        await expectRefused(edited, of: original, on: .postgres)
    }

    @Test func swappedNamesAreRefused() async {
        let original = base()
        var edited = original
        edited.columns[0].name = "email"
        edited.columns[1].name = "id"
        await expectRefused(edited, of: original, on: .mysql)
    }

    /// A row without a name is skipped as an added column, but the column it
    /// stands for was still dropped.
    @Test func aClearedNameIsRefused() async {
        let original = base()
        var edited = original
        edited.columns[1].name = ""
        await expectRefused(edited, of: original, on: .sqlite)
    }

    /// By name alone this reads as "drop email", which drops the values of
    /// the wrong column.
    @Test func aRenameToTheNameOfADeletedColumnIsRefused() async {
        let original = base()
        var edited = original
        edited.columns.remove(at: 1)
        edited.columns[0].name = "email"
        await expectRefused(edited, of: original, on: .postgres)
    }

    @Test func aRenameHoldsBackTheOtherEdits() async {
        var original = base()
        original.columns.append(ColumnDesign(name: "note"))
        var edited = original
        edited.columns[1].name = "mail"
        edited.columns.removeLast()
        edited.columns.append(ColumnDesign(name: "age", type: "integer"))
        edited.indexes = [IndexDesign(name: "idx_age", columns: ["age"])]
        await expectRefused(edited, of: original, on: .sqlserver)
    }

    @Test func aDeletedColumnIsStillDropped() {
        let original = base()
        var edited = original
        edited.columns.remove(at: 1)
        #expect(TableAlteration(original: original, edited: edited, driver: .postgres).statements(dialect: dialect)
            == [#"ALTER TABLE "users" DROP COLUMN "email""#])

        edited.columns.append(ColumnDesign(name: "mail", type: "text"))
        #expect(TableAlteration(original: original, edited: edited, driver: .postgres).statements(dialect: dialect)
            == [#"ALTER TABLE "users" ADD COLUMN "mail" text"#, #"ALTER TABLE "users" DROP COLUMN "email""#])
    }

    /// A row added in the designer has no column behind it, so its name can
    /// change until it is applied.
    @Test func anAddedColumnCanBeNamedAgain() {
        let original = base()
        var edited = original
        edited.columns.append(ColumnDesign(name: "ag", type: "integer"))
        edited.columns[2].name = "age"
        #expect(TableAlteration(original: original, edited: edited, driver: .mysql).statements(dialect: dialect)
            == [#"ALTER TABLE "users" ADD COLUMN "age" integer"#])
    }
}
