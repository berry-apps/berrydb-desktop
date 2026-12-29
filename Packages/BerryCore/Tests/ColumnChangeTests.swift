import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Testing

@testable import BerryCore
@testable import BerryDriverKit

/// Changes of a column's type, NULL rule and default on the engines that have
/// a statement for them. SQLite and libSQL are in `DesignEditDiffTests`.
@Suite("Change of a column")
struct ColumnChangeTests {
    private static let table = TableRef(database: "s", name: "t")

    private func design(_ definition: ColumnDefinition) -> TableDesign {
        var design = TableDesign(
            name: Self.table.name, database: Self.table.database, columns: [ColumnDesign(name: definition.name, type: "")]
        )
        design.take([definition])
        return design
    }

    private func mysql(_ definition: String) throws -> ColumnDefinition {
        let sql = "CREATE TABLE `t` (\n  \(definition)\n) ENGINE=InnoDB"
        let column = try #require(CreateTableText(sql, quotesNames: true)?.columns.first)
        var read = ColumnDefinition(
            name: column.name, type: column.type, isNullable: column.isNullable, defaultValue: column.defaultValue
        )
        read.text = column
        return read
    }

    private func plan(
        _ driver: DriverID, _ definition: ColumnDefinition, _ edit: (inout ColumnDesign) -> Void
    ) -> SchemaChangePlan {
        let original = design(definition)
        var edited = original
        edit(&edited.columns[0])
        return DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    private func sqls(
        _ driver: DriverID, _ definition: ColumnDefinition, _ edit: (inout ColumnDesign) -> Void
    ) throws -> [String] {
        let planned = plan(driver, definition, edit)
        #expect(planned.blocked.isEmpty)
        let emitter = try #require(driver.schemaChangeEmitter)
        return try emitter.statements(for: planned, dialect: driver.testDialect).map(\.sql)
    }

    // MARK: PostgreSQL

    @Test func postgresChangesOnlyWhatWasEdited() throws {
        var column = ColumnDefinition(name: "a", type: "character varying(50)", isNullable: true, defaultValue: "'x'::character varying")
        column.collation = "pg_catalog.\"C\""
        let alter = #"ALTER TABLE "s"."t" "#
        #expect(try sqls(.postgres, column) { $0.isNullable = false } == [alter + #"ALTER COLUMN "a" SET NOT NULL"#])
        #expect(try sqls(.postgres, column) { $0.defaultValue = "'y'" } == [alter + #"ALTER COLUMN "a" SET DEFAULT 'y'"#])
        #expect(try sqls(.postgres, column) { $0.defaultValue = "" } == [alter + #"ALTER COLUMN "a" DROP DEFAULT"#])
        #expect(try sqls(.postgres, column) { $0.type = "text" }
            == [alter + #"ALTER COLUMN "a" TYPE text COLLATE pg_catalog."C""#])
        #expect(try sqls(.postgres, column) { $0.type = #"text COLLATE "POSIX""# }
            == [alter + #"ALTER COLUMN "a" TYPE text COLLATE "POSIX""#])
    }

    /// The old default is gone before the type changes, and the new one comes
    /// after it.
    @Test func postgresOrdersTheParts() throws {
        var column = ColumnDefinition(name: "a", type: "text", isNullable: true, defaultValue: "'x'::text")
        column.collation = "pg_catalog.\"C\""
        #expect(try sqls(.postgres, column) { ($0.name, $0.type, $0.defaultValue, $0.isNullable) = ("b", "integer", "1", false) } == [
            #"ALTER TABLE "s"."t" RENAME COLUMN "a" TO "b""#,
            #"ALTER TABLE "s"."t" ALTER COLUMN "b" DROP DEFAULT, ALTER COLUMN "b" TYPE integer, "#
                + #"ALTER COLUMN "b" SET DEFAULT 1, ALTER COLUMN "b" SET NOT NULL"#,
        ])
    }

    @Test(arguments: [
        ("smallint", "integer", true), ("integer", "int8", true), ("bigint", "integer", false),
        ("character varying(5)", "varchar(9)", true), ("character varying(9)", "varchar(5)", false),
        ("character varying(9)", "varchar", true), ("character varying", "varchar(9)", false),
        ("character varying(9)", "text", true), ("character(9)", "text", false), ("integer[]", "bigint[]", false),
        ("numeric(10,2)", "numeric(12,2)", false), ("text", "varchar(9)", false), ("integer", "text", false),
    ])
    func wideningNeedsNoTick(from old: String, to new: String, keeps: Bool) {
        let planned = plan(.postgres, ColumnDefinition(name: "a", type: old, isNullable: true)) { $0.type = new }
        let converted: Set<String> = keeps ? [] : ["a"]
        // A wider integer keeps its values and still has the table rewritten.
        let kept: Set<ChangeRisk> = old.contains("int") ? [.tableRewritten] : []
        let risks: Set<ChangeRisk> = keeps ? kept : [.valuesConverted(column: "a")]
        #expect(planned.convertedColumns == converted)
        #expect(planned.changes.map { planned.risks(of: $0) } == [risks])
    }

    /// The usual reason to widen a serial column is that its numbers run out,
    /// and the sequence ends where it did. An identity column takes its own
    /// along.
    @Test(arguments: [
        ("nextval('t_a_seq'::regclass)", "bigint", true), ("7", "bigint", false), (nil, "bigint", false),
        ("nextval('t_a_seq'::regclass)", "integer", false),
    ] as [(String?, String, Bool)])
    func aWidenedSerialColumnKeepsItsSequence(value: String?, type: String, isNamed: Bool) {
        let column = ColumnDefinition(name: "a", type: "integer", isNullable: false, defaultValue: value)
        let planned = plan(.postgres, column) { ($0.name, $0.type) = ("b", type) }
        let risks = planned.changes.reduce(into: Set<ChangeRisk>()) { $0.formUnion(planned.risks(of: $1)) }
        #expect(risks.contains(.sequenceKept(column: "b")) == isNamed)
    }

    /// A new type resets how values are stored, unless the statement says it.
    @Test func storageSettingsAreGivenAgainWithANewType() throws {
        var column = ColumnDefinition(name: "a", type: "character varying(20)", isNullable: true)
        column.settings = ["SET STORAGE EXTERNAL", "SET COMPRESSION lz4"]
        let alter = #"ALTER TABLE "s"."t" ALTER COLUMN "a" "#
        #expect(try sqls(.postgres, column) { $0.type = "text" } == [
            alter + #"TYPE text, ALTER COLUMN "a" SET STORAGE EXTERNAL, ALTER COLUMN "a" SET COMPRESSION lz4"#,
        ])
        #expect(try sqls(.postgres, column) { $0.type = "integer" } == [alter + "TYPE integer"])
        #expect(try sqls(.postgres, column) { $0.isNullable = false } == [alter + "SET NOT NULL"])
    }

    // MARK: MySQL and MariaDB

    @Test func mysqlRepeatsTheRestOfTheColumn() throws {
        let column = try mysql(
            "`a` varchar(20) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'x' COMMENT 'it''s' /*!80023 INVISIBLE */"
        )
        let kept = "CHARACTER SET latin1 COLLATE latin1_bin"
        #expect(try sqls(.mysql, column) { $0.type = "varchar(50)" } == [
            "ALTER TABLE `s`.`t` MODIFY COLUMN `a` varchar(50) \(kept) NOT NULL DEFAULT 'x' COMMENT 'it''s' /*!80023 INVISIBLE */",
        ])
        #expect(try sqls(.mysql, column) { ($0.isNullable, $0.defaultValue) = (true, "") } == [
            "ALTER TABLE `s`.`t` MODIFY COLUMN `a` varchar(20) \(kept) NULL COMMENT 'it''s' /*!80023 INVISIBLE */",
        ])
        #expect(try sqls(.mysql, column) { ($0.type, $0.defaultValue) = ("int", "1") } == [
            "ALTER TABLE `s`.`t` MODIFY COLUMN `a` int NOT NULL DEFAULT 1 COMMENT 'it''s' /*!80023 INVISIBLE */",
        ])
    }

    /// A design that says something else than the text it came with.
    @Test func mysqlRepeatsTheTextWhereNothingWasChanged() throws {
        var original = design(try mysql("`a` int DEFAULT NULL CHECK (`a` > 0)"))
        original.columns[0].type = "bigint GENERATED ALWAYS AS (`b`) STORED"
        (original.columns[0].isNullable, original.columns[0].defaultValue) = (false, "1")
        let emitter = try #require(DriverID.mysql.schemaChangeEmitter)
        func sqls(_ edit: (inout ColumnDesign) -> Void) throws -> [String] {
            var edited = original
            edit(&edited.columns[0])
            let plan = DesignEditDiff.plan(original: original, edited: edited, driver: .mysql)
            #expect(plan.blocked.isEmpty)
            return try emitter.statements(for: plan, dialect: MySQLDialect()).map(\.sql)
        }
        let modify = "ALTER TABLE `s`.`t` MODIFY COLUMN `a` "
        #expect(try sqls { $0.definition?.text?.set(.other("COMMENT"), to: "COMMENT 'c'") }
            == [modify + "int DEFAULT NULL COMMENT 'c' CHECK (`a` > 0)"])
        #expect(try sqls { $0.defaultValue = "2" } == [modify + "int DEFAULT 2 CHECK (`a` > 0)"])
        #expect(try sqls { $0.type = "smallint" } == [modify + "smallint DEFAULT NULL CHECK (`a` > 0)"])
    }

    @Test func mysqlKeepsAutoIncrementAndOnUpdate() throws {
        #expect(try sqls(.mysql, mysql("`a` int NOT NULL AUTO_INCREMENT")) { $0.type = "bigint" }
            == ["ALTER TABLE `s`.`t` MODIFY COLUMN `a` bigint NOT NULL AUTO_INCREMENT"])
        let seen = "`a` timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP"
        #expect(try sqls(.mysql, mysql(seen)) { $0.type = "datetime" }
            == ["ALTER TABLE `s`.`t` MODIFY COLUMN `a` datetime NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP"])
    }

    /// Two columns that swap names and change are still one statement.
    @Test func mysqlRenamesAndChangesInOneClause() throws {
        var original = TableDesign(
            name: "t", database: "s", columns: [ColumnDesign(name: "a", type: ""), ColumnDesign(name: "b", type: "")]
        )
        original.take([try mysql("`a` int DEFAULT NULL"), try mysql("`b` varchar(9) DEFAULT NULL")])
        var edited = original
        (edited.columns[0].name, edited.columns[0].type) = ("b", "bigint")
        edited.columns[1].name = "a"
        let plan = DesignEditDiff.plan(original: original, edited: edited, driver: .mysql)
        #expect(plan.blocked.isEmpty)
        let emitter = try #require(DriverID.mysql.schemaChangeEmitter)
        #expect(try emitter.statements(for: plan, dialect: MySQLDialect()).map(\.sql)
            == ["ALTER TABLE `s`.`t`\n  RENAME COLUMN `b` TO `a`,\n  CHANGE COLUMN `a` `b` bigint DEFAULT NULL"])
    }

    /// Outside strict mode the server stores 0 or '' for a NULL.
    @Test func notNullHasToBeTickedOnMySQL() throws {
        let column = try mysql("`a` int DEFAULT NULL")
        #expect(plan(.mysql, column) { $0.isNullable = false }.convertedColumns == ["a"])
        #expect(plan(.mysql, column) { $0.defaultValue = "1" }.convertedColumns.isEmpty)
        let plain = ColumnDefinition(name: "a", type: "int", isNullable: true)
        #expect(plan(.postgres, plain) { $0.isNullable = false }.convertedColumns.isEmpty)
        #expect(plan(.sqlserver, plain) { $0.isNullable = false }.convertedColumns.isEmpty)
    }

    /// Without strict mode no error stops a conversion that loses values.
    @Test func mysqlWithoutStrictModeReplacesValues() throws {
        var column = try mysql("`a` varchar(9) DEFAULT NULL")
        func risks(_ edit: (inout ColumnDesign) -> Void) -> [Set<ChangeRisk>] {
            let planned = plan(.mysql, column, edit)
            return planned.changes.map { planned.risks(of: $0) }
        }
        #expect(risks { $0.type = "int" } == [[.valuesConverted(column: "a")]])
        column.replacesValues = true
        #expect(risks { $0.type = "int" } == [[.valuesConverted(column: "a"), .valuesReplaced(column: "a")]])
        #expect(risks { $0.isNullable = false } == [[.valuesConverted(column: "a"), .valuesReplaced(column: "a")]])
        #expect(risks { $0.defaultValue = "'x'" } == [[]])
    }

    @Test func aTimestampThatWouldGetADefaultIsBlocked() throws {
        var column = try mysql("`a` timestamp NULL DEFAULT NULL")
        column.timestampsAreImplicit = true
        #expect(plan(.mysql, column) { $0.isNullable = false }.blocked.map(\.reason)
            == [.columnHas("explicit_defaults_for_timestamp = OFF")])
        #expect(try sqls(.mysql, column) { $0.type = "timestamp(3)" }
            == ["ALTER TABLE `s`.`t` MODIFY COLUMN `a` timestamp(3) NULL DEFAULT NULL"])
    }

    @Test func aCheckThatNamesTheColumnStopsRenameWithChange() throws {
        let column = try mysql("`a` longtext DEFAULT NULL CHECK (json_valid(`a`))")
        #expect(plan(.mysql, column) { ($0.name, $0.isNullable) = ("b", false) }.blocked.map(\.reason) == [.checkNamesColumn])
        #expect(plan(.mysql, column) { $0.name = "b" }.changes == [.renameColumn(Self.table, from: "a", to: "b")])
        #expect(try sqls(.mysql, column) { $0.isNullable = false }
            == ["ALTER TABLE `s`.`t` MODIFY COLUMN `a` longtext NOT NULL CHECK (json_valid(`a`))"])
    }

    // MARK: SQL Server

    @Test func sqlServerStatesCollationAndNullRule() throws {
        var column = ColumnDefinition(name: "a", type: "varchar(20)", isNullable: false, defaultValue: "('x')")
        column.collation = "Latin1_General_BIN"
        column.defaultConstraint = "df_a"
        let alter = "ALTER TABLE [s].[t] "
        #expect(try sqls(.sqlserver, column) { $0.type = "varchar(50)" }
            == [alter + "ALTER COLUMN [a] varchar(50) COLLATE Latin1_General_BIN NOT NULL"])
        #expect(try sqls(.sqlserver, column) { $0.isNullable = true }
            == [alter + "ALTER COLUMN [a] varchar(20) COLLATE Latin1_General_BIN NULL"])
        #expect(try sqls(.sqlserver, column) { $0.defaultValue = "'y'" }
            == [alter + "DROP CONSTRAINT [df_a]", alter + "ADD CONSTRAINT [df_a] DEFAULT 'y' FOR [a]"])
        #expect(try sqls(.sqlserver, column) { $0.type = "int" } == [
            alter + "DROP CONSTRAINT [df_a]", alter + "ALTER COLUMN [a] int NOT NULL",
            alter + "ADD CONSTRAINT [df_a] DEFAULT ('x') FOR [a]",
        ])
        column.isDefaultNamedByServer = true
        #expect(try sqls(.sqlserver, column) { $0.defaultValue = "'y'" }.last == alter + "ADD DEFAULT 'y' FOR [a]")
        #expect(try sqls(.sqlserver, column) { $0.defaultValue = "" } == [alter + "DROP CONSTRAINT [df_a]"])
    }

    /// The server keeps a column as long as it has a default.
    @Test func sqlServerTakesTheDefaultOffARemovedColumn() throws {
        func plan(_ column: ColumnDefinition, isRead: Bool = true) -> (plan: SchemaChangePlan, original: TableDesign, edited: TableDesign) {
            var original = design(column)
            if !isRead { original.columns[0].definition = nil }
            var edited = original
            edited.columns = []
            return (DesignEditDiff.plan(original: original, edited: edited, driver: .sqlserver), original, edited)
        }
        var column = ColumnDefinition(name: "a", type: "int", isNullable: false, defaultValue: "((1))")
        column.defaultConstraint = "df_a"
        let emitter = try #require(DriverID.sqlserver.schemaChangeEmitter)
        let removal = plan(column).plan
        #expect(removal.blocked.isEmpty)
        #expect(try emitter.statements(for: removal, dialect: DriverID.sqlserver.testDialect).map(\.sql)
            == ["ALTER TABLE [s].[t] DROP CONSTRAINT [df_a]", "ALTER TABLE [s].[t] DROP COLUMN [a]"])

        let unread = plan(column, isRead: false)
        #expect(unread.plan.blocked.map(\.reason) == [.columnKept(by: "DEFAULT")] && unread.plan.changes.isEmpty)
        #expect(unread.plan.blocked.first?.reverted(in: unread.edited, original: unread.original) == unread.original)
        var bound = ColumnDefinition(name: "a", type: "int", isNullable: false)
        bound.obstacle = .attribute("sp_bindefault")
        #expect(plan(bound).plan.blocked.map(\.reason) == [.columnKept(by: "sp_bindefault")])
        // Others go with the column.
        bound.obstacle = .attribute("SPARSE")
        #expect(plan(bound).plan.blocked.isEmpty)
    }

    // MARK: Refusals

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func whatCannotBeRepeatedIsBlocked(driver: DriverID) throws {
        var column = driver == .mysql ? try mysql("`a` int DEFAULT NULL") : ColumnDefinition(name: "a", type: "int", isNullable: true)
        let edits: [(inout ColumnDesign) -> Void] = [
            { $0.type = "bigint" }, { $0.isNullable = false }, { $0.defaultValue = "1" },
        ]
        let reasons: [(ColumnDefinition.Obstacle, BlockedEdit.Reason)] = [
            (.generated, .columnIsGenerated), (.unreadable, .columnUnreadable), (.attribute("SPARSE"), .columnHas("SPARSE")),
        ]
        for (obstacle, reason) in reasons {
            column.obstacle = obstacle
            for edit in edits {
                let original = design(column)
                var edited = original
                edit(&edited.columns[0])
                let plan = DesignEditDiff.plan(original: original, edited: edited, driver: driver)
                #expect(plan.blocked.map(\.reason) == [reason] && plan.changes.isEmpty)
                #expect(plan.blocked.first?.reverted(in: edited, original: original) == original)
            }
            // A rename says nothing about the definition.
            #expect(plan(driver, column) { $0.name = "b" }.blocked.isEmpty)
        }
        column.obstacle = nil
        #expect(plan(driver, column) { $0.type = " " }.blocked.map(\.reason) == [.typeMissing])
        #expect(plan(driver, column) { $0.type = "int " } == SchemaChangePlan())
    }

    /// The text of the column has the expression in it, so a comment can be
    /// changed, unless something of the column is not in the text.
    @Test func aGeneratedColumnTakesAComment() throws {
        func commented(_ definition: String, timestampsAreImplicit: Bool = false) throws -> SchemaChangePlan {
            var column = try mysql(definition)
            column.obstacle = .generated
            column.timestampsAreImplicit = timestampsAreImplicit
            return plan(.mysql, column) { $0.definition?.text?.set(.other("COMMENT"), to: "COMMENT 'c'") }
        }
        let emitter = try #require(DriverID.mysql.schemaChangeEmitter)
        for isImplicit in [false, true] {
            let twice = try commented("`a` int GENERATED ALWAYS AS (`b` * 2) VIRTUAL COMMENT 'x'", timestampsAreImplicit: isImplicit)
            #expect(try emitter.statements(for: twice, dialect: DriverID.mysql.testDialect).map(\.sql)
                == ["ALTER TABLE `s`.`t` MODIFY COLUMN `a` int GENERATED ALWAYS AS (`b` * 2) VIRTUAL COMMENT 'c'"])
        }
        // One in the comment goes away with it.
        #expect(try commented(#"`a` int GENERATED ALWAYS AS (`b` * 2) VIRTUAL COMMENT 'C:\\'"#).blocked.isEmpty)
        let refused: [(String, Bool, BlockedEdit.Reason)] = [
            ("`a` timestamp(6) GENERATED ALWAYS AS ROW START", false, .columnIsGenerated),
            (#"`a` varchar(9) GENERATED ALWAYS AS (concat(`b`,'\\')) VIRTUAL"#, false, .columnIsGenerated),
            (#"`a` varchar(9) GENERATED ALWAYS AS (`b`) VIRTUAL CHECK (`a` <> '\\')"#, false, .columnIsGenerated),
            ("`a` timestamp GENERATED ALWAYS AS (`b`) VIRTUAL", true, .columnHas("explicit_defaults_for_timestamp = OFF")),
        ]
        for (definition, isImplicit, reason) in refused {
            let plan = try commented(definition, timestampsAreImplicit: isImplicit)
            #expect(plan.blocked.map(\.reason) == [reason] && plan.changes.isEmpty, "\(definition)")
        }
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func aChangeAndItsInverseSwapTheTwo(driver: DriverID) throws {
        let column = driver == .mysql ? try mysql("`a` int DEFAULT NULL") : ColumnDefinition(name: "a", type: "int", isNullable: true)
        let change = try #require(plan(driver, column) { $0.type = "bigint" }.changes.first)
        guard case .alterColumn(let table, let from, let to) = change else { Issue.record("\(change)"); return }
        #expect(change.inverse == .alterColumn(table, from: to, to: from))
        #expect(from.type == "int" && to.type == "bigint")
    }

    // MARK: Reading the columns

    /// A refusal is lasting, so the designer opens without the definitions.
    /// After a deadlock they would only seem to be missing.
    @Test func aDeadlockIsNoMissingDefinition() async throws {
        let refused = RefusingIntrospector(error: .queryFailed(message: "denied", code: 229))
        #expect(try await TableDesign.load(Self.table, from: refused).columns.map(\.definition) == [nil])

        var fields = ServerErrorFields()
        fields.code = "40P01"
        let errors: [DriverError] = [
            .queryFailed(message: "deadlock", code: 1205), .queryFailed(message: "deadlock", code: nil, fields: fields),
        ]
        for error in errors {
            await #expect(throws: DriverError.self) {
                try await TableDesign.load(Self.table, from: RefusingIntrospector(error: error))
            }
        }
    }
}

private struct RefusingIntrospector: ColumnDefinitionReading {
    let error: DriverError

    func columnDefinitions(of table: TableRef) async throws -> [ColumnDefinition] { throw error }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        let column = ColumnInfo(name: "a", declaredType: "int", isNullable: true, defaultValue: nil, isPrimaryKey: false)
        return TableDetail(ref: ref, columns: [column], indexes: [], foreignKeys: [])
    }
    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw error }
    func ddl(of object: SchemaObject) async throws -> String { "" }
}
