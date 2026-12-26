import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import Foundation
import Testing

@testable import BerryCore

/// What is left of a design after a run that stopped. MySQL and MariaDB keep
/// each statement that ran, so the statements here are theirs.
@Suite("Schema run")
struct SchemaRunTests {
    private static let refused = DriverError.queryFailed(message: "refused", code: nil)

    private func table(_ name: String, _ columns: [String]) -> TableDesign {
        TableDesign(name: name, database: "shop", columns: (["id"] + columns).map {
            ColumnDesign(name: $0, type: "int", isNullable: $0 != "id", isPrimaryKey: $0 == "id")
        })
    }

    /// The table read again: the same names, and other ids.
    private func reading(of table: TableDesign) -> TableDesign {
        var again = TableDesign(name: table.name, database: table.database)
        for column in table.columns {
            again.columns.append(ColumnDesign(name: column.name, type: column.type, isNullable: column.isNullable, isPrimaryKey: column.isPrimaryKey))
        }
        for index in table.indexes { again.indexes.append(IndexDesign(name: index.name, columns: index.columns, isUnique: index.isUnique)) }
        return again
    }

    private func stopped(after applied: Int, of statements: [PlannedStatement], mayBeApplied: Bool = false) -> PartialApplyError {
        let sqls = statements.map(\.sql)
        return PartialApplyError(
            applied: Array(sqls.prefix(applied)), failedStatement: sqls[applied], notRun: Array(sqls.dropFirst(applied + 1)),
            total: sqls.count, failedAt: StatementFailure(index: applied, line: nil, error: Self.refused), failedMayBeApplied: mayBeApplied
        )
    }

    enum Taken: CaseIterable, CustomTestStringConvertible {
        case byARenamedColumn, byANewColumn, byEachOther

        var testDescription: String { "\(self)" }

        func edit(_ table: inout TableDesign) {
            switch self {
            case .byARenamedColumn:
                table.columns.remove(at: 1)
                table.columns[1].name = "a"
            case .byANewColumn:
                table.columns.remove(at: 1)
                table.columns.append(ColumnDesign(name: "a", type: "int"))
            case .byEachOther:
                table.columns[1].name = "b"
                table.columns[2].name = "a"
            }
        }
    }

    /// By name, the column that is `a` now would be the one that was to go,
    /// and the rest of the plan would remove its values.
    @Test(arguments: Taken.allCases)
    func nothingIsLeftOfATableWhoseColumnsTookOldNames(taken: Taken) throws {
        let original = SchemaDesign(tables: [table("t", ["a", "b"]), table("u", ["t_id"])])
        var edited = original
        taken.edit(&edited.tables[0])
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "t_id", referencedTable: "t", referencedColumn: "id")]
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 2)

        let run = alteration.run(of: statements, endedBy: stopped(after: 1, of: statements))
        #expect(run.touched == [original.tables[0].id] && run.removed.isEmpty && run.unknown.isEmpty)
        let now = try #require(run.tables.first { $0.id == original.tables[0].id })
        #expect(Set(now.columns.map(\.id)) == Set(edited.tables[0].columns.map(\.id)))
        for column in edited.tables[0].columns {
            #expect(now.columns.first { $0.id == column.id }?.name == column.name)
        }

        let again = edited.tables[0].rebased(from: now, onto: reading(of: now), driver: .mysql)
        #expect(DesignEditDiff.plan(original: again.original, edited: again.design, driver: .mysql).changes == [])
        // The key is still to come.
        #expect(run.tables[1] == original.tables[1])
    }

    @Test func aRemovedTableIsNotTheOneThatTookItsName() throws {
        let (gone, other, third) = (table("a", ["x"]), table("b", ["y"]), table("c", ["a_id"]))
        let original = SchemaDesign(tables: [gone, other, third])
        var edited = SchemaDesign(tables: [other, third], dropped: [gone.id])
        edited.tables[0].name = "a"
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "a_id", referencedTable: "a", referencedColumn: "id")]
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 3)

        let run = alteration.run(of: statements, endedBy: stopped(after: 2, of: statements))
        #expect(run.removed == [gone.id])
        #expect(run.touched == [other.id])
        #expect(run.tables.map(\.id) == [other.id, third.id] && run.tables[0].name == "a")
        #expect(run.tables[0].columns == other.columns)
    }

    @Test func aNewTableThatTookTheNameOfARemovedOneIsFollowed() throws {
        let gone = table("a", ["x"])
        var new = table("a", ["y"])
        new.indexes = [IndexDesign(name: "i", columns: ["y"])]
        let alteration = TableAlteration(
            original: SchemaDesign(tables: [gone]), edited: SchemaDesign(tables: [new], dropped: [gone.id]), driver: .mysql
        )
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 3)
        let run = alteration.run(of: statements, endedBy: stopped(after: 2, of: statements))
        #expect(run.removed == [gone.id] && run.made == [new.id])
        let made = try #require(run.tables.first)
        #expect(run.tables.count == 1 && made.id == new.id && made.columns == new.columns)
        // The index is still to come.
        let left = DesignEditDiff.plan(original: SchemaDesign(tables: [made]), edited: SchemaDesign(tables: [new]), driver: .mysql)
        #expect(left.blocked == [] && left.changes == [.createIndex(TableRef(database: "shop", name: "a"), IndexSpec(name: "i", columns: ["y"]))])
    }

    /// The server lets them follow, also when two columns swap their names.
    @Test func indexesAndKeysFollowTheColumnsOfTheirTable() throws {
        var before = table("t", ["a", "b"])
        before.indexes = [IndexDesign(name: "i", columns: ["a", "b"]), IndexDesign(name: "old", columns: ["b"])]
        before.foreignKeys = [ForeignKeyDesign(column: "a", referencedTable: "p", referencedColumn: "a")]
        before.foreignKeys[0].constraintName = "k"
        var after = before
        after.columns[1].name = "b"
        after.columns[2].name = "a"
        after.indexes.remove(at: 1)
        after.indexes.append(IndexDesign(name: "new", columns: ["b"]))
        let alteration = TableAlteration(original: before, edited: after, driver: .mysql)
        let run = alteration.run(of: try alteration.plannedStatements(dialect: MySQLDialect()), endedBy: nil)
        let now = try #require(run.tables.first)
        #expect(now.indexes.map(\.name) == ["i", "new"])
        #expect(now.indexes.map(\.columns) == [["b", "a"], ["b"]])
        #expect(now.foreignKeys.first?.pairs == [.init(column: "b", referencedColumn: "a")])
        #expect(DesignEditDiff.edits(
            original: SchemaDesign(tables: [now]), edited: alteration.edited.settled(from: alteration.original, driver: .mysql), driver: .mysql
        ).isEmpty)
    }

    // MARK: Statements without an answer

    @Test func aStatementWithoutAnAnswerLeavesItsTableOpen() throws {
        let original = SchemaDesign(tables: [table("t", ["a"]), table("u", ["b"])])
        var edited = original
        edited.tables[0].columns.remove(at: 1)
        edited.tables[1].columns.remove(at: 1)
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 2)
        let run = alteration.run(of: statements, endedBy: stopped(after: 1, of: statements, mayBeApplied: true))
        #expect(run.touched == [original.tables[0].id] && run.unknown == [original.tables[1].id])
        #expect(run.tables[1] == original.tables[1])

        let first = UndoneApplyError(
            failedStatement: statements[0].sql, failedAt: StatementFailure(index: 0, line: nil, error: DriverError.cancelled),
            total: 2, failedMayBeApplied: true
        )
        #expect(alteration.run(of: statements, endedBy: first).unknown == [original.tables[0].id])
        let all = alteration.run(of: statements, endedBy: UnconfirmedApplyError(cause: DriverError.cancelled, total: 2))
        #expect(all.unknown == Set(original.tables.map(\.id)) && all.touched.isEmpty && !all.isNothing)
    }

    /// The run counted other statements than the ones at hand, so the
    /// position says nothing.
    @Test func anErrorAboutAnotherNumberOfStatementsLeavesEveryTableOpen() throws {
        let original = SchemaDesign(tables: [table("t", ["a"]), table("u", ["b"])])
        var edited = original
        edited.tables[0].columns.remove(at: 1)
        edited.tables[1].columns.remove(at: 1)
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 2)
        let listed = [PlannedStatement(sql: "SET SESSION lock_wait_timeout = 5")] + statements

        let run = alteration.run(of: listed, endedBy: stopped(after: 1, of: statements))
        #expect(run.unknown == Set(original.tables.map(\.id)))
        #expect(run.touched.isEmpty && run.changes.isEmpty && !run.isNothing)
        #expect(alteration.run(of: statements, endedBy: stopped(after: 1, of: statements)).changes == statements[0].changes)

        func undone(mayBeApplied: Bool) -> UndoneApplyError {
            UndoneApplyError(
                failedStatement: statements[0].sql, failedAt: StatementFailure(index: 0, line: nil, error: DriverError.cancelled),
                total: 2, failedMayBeApplied: mayBeApplied
            )
        }
        #expect(alteration.run(of: listed, endedBy: undone(mayBeApplied: true)).unknown == Set(original.tables.map(\.id)))
        #expect(alteration.run(of: listed, endedBy: undone(mayBeApplied: false)).isNothing)
    }

    /// Planned any longer, a table that took the name would be removed next.
    @Test func aStepThatWasDoneAtTheStopRan() throws {
        let (gone, other) = (table("a", ["x"]), table("b", ["y"]))
        let original = SchemaDesign(tables: [gone, other])
        var edited = SchemaDesign(tables: [other], dropped: [gone.id])
        edited.tables[0].columns.append(ColumnDesign(name: "z", type: "int"))
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let statements = try alteration.plannedStatements(dialect: MySQLDialect())
        try #require(statements.count == 2)
        let cause = UndoneApplyError(
            failedStatement: statements[0].sql, failedAt: StatementFailure(index: 0, line: nil, error: DriverError.cancelled),
            total: 2, failedMayBeApplied: true
        )
        func run(total: Int) -> SchemaRun {
            let error = UnfinishedChangeError(remains: .completedStep(done: 1, total: total), removal: nil, cause: cause)
            return alteration.run(of: statements, endedBy: error)
        }
        let done = run(total: 2)
        #expect(done.removed == [gone.id] && done.touched.isEmpty && done.unknown.isEmpty)
        #expect(done.changes == statements[0].changes)
        let unclear = run(total: 3)
        #expect(unclear.removed.isEmpty && unclear.unknown == Set(original.tables.map(\.id)))
    }

    /// The server was asked after the stop: the index is there and incomplete.
    /// Everything planned for the table is still to do.
    @Test func aStoppedBuildOfAnIndexLeavesNothingOpen() throws {
        let original = SchemaDesign(tables: [table("t", ["a"])])
        var edited = original
        edited.tables[0].columns.append(ColumnDesign(name: "b", type: "int"))
        edited.tables[0].indexes = [IndexDesign(name: "i", columns: ["a"])]
        let alteration = TableAlteration(original: original, edited: edited, driver: .postgres)
        let statements = try alteration.plannedStatements(dialect: PostgresDialect())
        try #require(statements.count == 2)
        func run(_ applied: Int, _ remains: UnfinishedChangeError.Remains) -> SchemaRun {
            let cause = stopped(after: applied, of: statements, mayBeApplied: true)
            return alteration.run(of: statements, endedBy: UnfinishedChangeError(remains: remains, removal: nil, cause: cause))
        }
        let known = run(1, .invalidIndex("i"))
        #expect(known.unknown.isEmpty && known.changes == statements[0].changes)
        #expect(known.tables[0].columns.map(\.name) == ["id", "a", "b"] && known.tables[0].indexes.isEmpty)
        #expect(run(1, .possibleIndex("i")).unknown == [original.tables[0].id])
    }

    /// What such a statement makes of the table is only known from a reading,
    /// unless all statements ran: then the table is what was wanted.
    @Test func aTableWithAnotherKeyOrCheckIsLeftOpen() {
        var original = SchemaDesign(tables: [table("t", ["a"]), table("u", ["b"])])
        original.tables[0].checks = []
        var edited = original
        edited.tables[0].checks = [CheckDesign(name: "d", condition: "a > 0")]
        let ref = TableRef(database: "shop", name: "t")
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let last = SchemaChange.dropColumn(TableRef(database: "shop", name: "u"), ColumnSpec(name: "b", type: "int"))
        let changes: [SchemaChange] = [
            .addKey(ref, KeySpec(columns: ["a"], isPrimary: true)), .dropCheck(ref, CheckSpec(name: "c", condition: "a > 0")),
            .renameConstraint(ref, from: "c", to: "d"),
        ]
        for change in changes {
            let statements = [PlannedStatement(sql: "ALTER", changes: [change]), PlannedStatement(sql: "LAST", changes: [last])]
            let part = alteration.run(of: statements, endedBy: stopped(after: 1, of: statements))
            #expect(part.unknown == [original.tables[0].id] && part.changes == [change])
            #expect(part.tables[0].checks == [])
            let whole = alteration.run(of: statements, endedBy: nil)
            #expect(whole.unknown.isEmpty && whole.touched == Set(original.tables.map(\.id)))
            #expect(whole.tables[0].checks == edited.tables[0].checks)
        }
    }

    /// The statement can name a key for which the design has no name.
    @Test func aKeyIsFollowedByWhatItIsOn() throws {
        let original = SchemaDesign(tables: [table("t", []), table("u", ["t_id"])])
        var edited = original
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "t_id", referencedTable: "t", referencedColumn: "id")]
        let alteration = TableAlteration(original: original, edited: edited, driver: .mysql)
        let named = ForeignKeySpec(constraintName: "u_t_id_fkey", column: "t_id", referencedTable: "t", referencedColumn: "id")
        let table = TableRef(database: "shop", name: "u")
        let run = alteration.run(of: [PlannedStatement(sql: "ALTER", changes: [.addForeignKey(table, named)])], endedBy: nil)
        #expect(run.tables[1].foreignKeys.map(\.id) == edited.tables[1].foreignKeys.map(\.id))
    }

    @Test func whatWasRolledBackLeavesNothing() throws {
        let before = table("t", ["a"])
        var after = before
        after.columns[1].name = "b"
        let alteration = TableAlteration(original: before, edited: after, driver: .postgres)
        let statements = try alteration.plannedStatements(dialect: PostgresDialect())
        let undone = UndoneApplyError(
            failedStatement: statements[0].sql, failedAt: StatementFailure(index: 0, line: nil, error: Self.refused),
            total: 1, failedMayBeApplied: false
        )
        let run = alteration.run(of: statements, endedBy: undone)
        #expect(run.isNothing && run.tables == [before])
        #expect(alteration.run(of: statements, endedBy: TableChangedError(table: TableRef(name: "t"))).isNothing)
    }
}
