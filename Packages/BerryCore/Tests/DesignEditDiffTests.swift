import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Which changes an edit of a table's design is, and which edits are blocked.
@Suite("Design edit diff")
struct DesignEditDiffTests {
    private static let sqlEngines: [DriverID] = [.postgres, .mysql, .sqlite, .libsql, .sqlserver]
    private static let table = TableRef(database: "sales", name: "orders")

    /// `customer_id` has a foreign key and is in an index with `code`.
    private let original = TableDesign(
        name: Self.table.name, database: Self.table.database,
        columns: [
            ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true),
            ColumnDesign(name: "customer_id", type: "int"),
            ColumnDesign(name: "code", type: "text"),
        ],
        indexes: [IndexDesign(name: "idx_a", columns: ["customer_id", "code"])],
        foreignKeys: [ForeignKeyDesign(
            column: "customer_id", referencedSchema: "crm", referencedTable: "customers", referencedColumn: "id"
        )]
    )

    private func plan(_ driver: DriverID = .postgres, _ edit: (inout TableDesign) -> Void) -> SchemaChangePlan {
        var edited = original
        edit(&edited)
        return DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    /// The reasons `edit` is blocked for. Undoing every one of them has to
    /// leave the table as it was.
    private func blockedReasons(
        _ driver: DriverID = .postgres, sourceLocation: SourceLocation = #_sourceLocation,
        _ edit: (inout TableDesign) -> Void
    ) -> [BlockedEdit.Reason] {
        var edited = original
        edit(&edited)
        let blocked = DesignEditDiff.plan(original: original, edited: edited, driver: driver).blocked
        for item in blocked { edited = item.reverted(in: edited, original: original) }
        #expect(edited == original, sourceLocation: sourceLocation)
        return blocked.map(\.reason)
    }

    // MARK: Renamed columns

    @Test(arguments: sqlEngines)
    func renameOfForeignKeyColumnIsNotBlocked(driver: DriverID) {
        let plan = plan(driver) { $0.columns[1].name = "client_id" }
        #expect(plan.blocked.isEmpty)
        #expect(plan.changes == [.renameColumn(Self.table, from: "customer_id", to: "client_id")])
    }

    /// The index and the key may still hold the old name, or have been
    /// retyped with the new one; neither is a change to them.
    @Test(arguments: ["customer_id", "client_id", "CLIENT_ID"])
    func renameDoesNotRebuildIndex(nameInIndexAndKey: String) {
        let plan = plan { design in
            design.columns[1].name = "client_id"
            design.indexes[0].columns = [nameInIndexAndKey, "code"]
            design.foreignKeys[0].column = nameInIndexAndKey
        }
        #expect(plan == SchemaChangePlan(changes: [.renameColumn(Self.table, from: "customer_id", to: "client_id")]))
    }

    @Test func aChangeOfCaseIsARename() {
        #expect(plan { $0.columns[2].name = "Code" }.changes == [.renameColumn(Self.table, from: "code", to: "Code")])
    }

    /// A new index is created after the rename, so it needs the final name
    /// even when it was typed with the old one.
    @Test func newIndexAndKeyUseTheFinalColumnName() {
        let plan = plan { design in
            design.columns[2].name = "sku"
            design.indexes.append(IndexDesign(name: "idx_b", columns: ["code"]))
            design.foreignKeys.append(ForeignKeyDesign(column: "code", referencedTable: "skus", referencedColumn: "id"))
        }
        #expect(plan.blocked.isEmpty)
        #expect(plan.changes == [
            .renameColumn(Self.table, from: "code", to: "sku"),
            .createIndex(Self.table, IndexSpec(name: "idx_b", columns: ["sku"])),
            .addForeignKey(Self.table, ForeignKeySpec(column: "sku", referencedTable: "skus", referencedColumn: "id")),
        ])
    }

    /// The column that is removed goes first, so the name is free.
    @Test func aColumnCanTakeTheNameOfARemovedOne() {
        let plan = plan { design in
            design.columns.remove(at: 2)
            design.columns[1].name = "code"
            design.indexes = []
        }
        #expect(plan.blocked.isEmpty)
        #expect(plan.changes == [
            .dropColumn(Self.table, ColumnSpec(name: "code", type: "text")),
            .renameColumn(Self.table, from: "customer_id", to: "code"),
        ])
    }

    /// PostgreSQL gets no statement for an index removed with its column, so
    /// its name is free only once the column is gone.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func anIndexCanTakeTheNameOfARemovedOne(driver: DriverID) {
        var table = original
        table.indexes.append(IndexDesign(name: "idx_b", columns: ["customer_id"]))
        var edited = table
        edited.columns.remove(at: 2)
        edited.indexes.remove(at: 0)
        edited.indexes[0].name = "idx_a"

        let plan = DesignEditDiff.plan(original: table, edited: edited, driver: driver)

        let dropIndex = SchemaChange.dropIndex(Self.table, IndexSpec(name: "idx_a", columns: ["customer_id", "code"]))
        #expect(plan.blocked.isEmpty)
        #expect(plan.changes == (driver == .postgres ? [] : [dropIndex]) + [
            .dropColumn(Self.table, ColumnSpec(name: "code", type: "text")),
            .renameIndex(Self.table, from: "idx_b", to: "idx_a"),
        ])
    }

    @Test(arguments: [DriverID.postgres, .sqlite, .libsql, .sqlserver])
    func cyclicRenameIsBlockedOutsideMySQL(driver: DriverID) {
        func swapNames(_ design: inout TableDesign) {
            design.columns[1].name = "code"
            design.columns[2].name = "customer_id"
        }
        #expect(blockedReasons(driver, swapNames) == [.renameCycle(["customer_id", "code"])])
        #expect(plan(.mysql, swapNames).blocked.isEmpty)
    }

    /// Clearing the name field is not a request to remove the column.
    @Test(arguments: sqlEngines, ["", "  "])
    func aClearedNameIsBlocked(driver: DriverID, name: String) {
        #expect(blockedReasons(driver) { $0.columns[1].name = name } == [.incomplete])
        #expect(blockedReasons(driver) { $0.indexes[0].name = name } == [.incomplete])
        #expect(plan(driver) { $0.columns[1].name = name }.changes.isEmpty)
    }

    // MARK: Blocked edits

    @Test(arguments: sqlEngines)
    func typeChangeIsBlockedNotWarned(driver: DriverID) {
        // The other engines have statements for these, and need the whole
        // definition of the column, which `original` does not hold.
        let hasNoStatement = driver == .sqlite || driver == .libsql
        #expect(blockedReasons(driver) { $0.columns[2].type = "varchar(9)" } == [hasNoStatement ? .typeChanged : .columnUnreadable])
        #expect(blockedReasons(driver) { $0.columns[2].isNullable = false }
            == [hasNoStatement ? .nullabilityChanged : .columnUnreadable])
        #expect(blockedReasons(driver) { $0.columns[2].defaultValue = "'x'" }
            == [hasNoStatement ? .defaultChanged : .columnUnreadable])
        #expect(blockedReasons(driver) { $0.columns[2].isPrimaryKey = true } == [hasNoStatement ? .primaryKeyChanged : .keyUnread])
        #expect(plan(driver) { $0.columns[2].defaultValue = " " } == SchemaChangePlan())
    }

    /// The rest of the plan is kept, so undoing the blocked edit is enough.
    @Test func undoingOneEditKeepsTheOthers() throws {
        var edited = original
        edited.columns[2].type = "varchar(9)"
        edited.columns[2].name = "sku"
        let blocked = try #require(DesignEditDiff.plan(original: original, edited: edited, driver: .postgres).blocked.first)

        let reverted = blocked.reverted(in: edited, original: original)

        #expect(DesignEditDiff.plan(original: original, edited: reverted, driver: .postgres)
            == SchemaChangePlan(changes: [.renameColumn(Self.table, from: "code", to: "sku")]))
    }

    @Test(arguments: sqlEngines)
    func primaryKeyFlagOnNewColumnIsBlocked(driver: DriverID) {
        var edited = original
        edited.columns.append(ColumnDesign(name: "extra", type: "int", isPrimaryKey: true))
        let plan = DesignEditDiff.plan(original: original, edited: edited, driver: driver)
        // The other engines change a key that was read, and this one was not.
        let hasNoStatement = driver == .sqlite || driver == .libsql
        #expect(plan.blocked.map(\.reason) == [hasNoStatement ? .primaryKeyChanged : .keyUnread])
        // Undoing it leaves the new column, without the flag.
        #expect(plan.blocked[0].reverted(in: edited, original: original).columns.last?.isPrimaryKey == false)
    }

    @Test(arguments: sqlEngines)
    func schemaChangeOnExistingTableIsBlocked(driver: DriverID) {
        #expect(blockedReasons(driver) { $0.database = "archive" } == [.tableMoved])
        #expect(blockedReasons(driver) { $0.name = " " } == [.tableMoved])
    }

    @Test(arguments: sqlEngines)
    func foreignKeyRedefinitionIsBlocked(driver: DriverID) {
        // The other engines need the name of the key, which this one lacks.
        let reason: BlockedEdit.Reason = driver == .sqlite || driver == .libsql ? .foreignKeyChanged : .foreignKeyUnread
        #expect(blockedReasons(driver) { $0.foreignKeys[0].referencedTable = "people" } == [reason])
        #expect(blockedReasons(driver) { $0.foreignKeys[0].referencedColumn = "code" } == [reason])
        #expect(blockedReasons(driver) { $0.foreignKeys[0].column = "code" } == [reason])
        #expect(blockedReasons(driver) { $0.foreignKeys[0].onDelete = .cascade } == [reason])
        #expect(blockedReasons(driver) { $0.foreignKeys[0].onUpdate = .setNull } == [reason])
    }

    /// A key read with the name of its own schema and one that leaves it out
    /// are the same key.
    @Test(arguments: sqlEngines)
    func leavingOutTheOwnSchemaIsNotAChangeOfTheKey(driver: DriverID) {
        var table = original
        table.foreignKeys[0].referencedSchema = "sales"
        var edited = table
        edited.foreignKeys[0].referencedSchema = nil
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: driver) == SchemaChangePlan())
    }

    @Test(arguments: sqlEngines)
    func droppedForeignKeyIsBlocked(driver: DriverID) {
        let reason: BlockedEdit.Reason = driver == .sqlite || driver == .libsql ? .foreignKeyRemoved : .foreignKeyUnread
        #expect(blockedReasons(driver) { $0.foreignKeys = [] } == [reason])
    }

    @Test(arguments: [DriverID.sqlite, .libsql])
    func sqliteAddedForeignKeyIsBlocked(driver: DriverID) {
        let reasons = blockedReasons(driver) { design in
            design.foreignKeys.append(ForeignKeyDesign(column: "code", referencedTable: "skus", referencedColumn: "id"))
        }
        #expect(reasons == [.foreignKeyAdded])
    }

    @Test(arguments: [DriverID.sqlite, .libsql])
    func sqliteIndexRenameIsBlocked(driver: DriverID) {
        #expect(blockedReasons(driver) { $0.indexes[0].name = "idx_b" } == [.indexRenamed])
    }

    /// A partial index, for example. Its name and its removal are safe.
    @Test(arguments: sqlEngines)
    func anIndexWithMoreThanItsColumnsIsNotBuiltAgain(driver: DriverID) {
        var table = original
        table.indexes[0].extras = ["WHERE (a > 1)"]
        func plan(_ edit: (inout TableDesign) -> Void) -> SchemaChangePlan {
            var edited = table
            edit(&edited)
            return DesignEditDiff.plan(original: table, edited: edited, driver: driver)
        }
        #expect(plan { $0.indexes[0].isUnique = true } == SchemaChangePlan(blocked: [
            BlockedEdit(subject: .index(table.indexes[0].id), name: "idx_a", reason: .indexHas(["WHERE (a > 1)"])),
        ]))
        #expect(plan { $0.indexes = [] }.blocked.isEmpty)
        #expect(plan { $0.columns[1].name = "client_id" }.blocked.isEmpty)
        table.indexes[0].extras = nil
        #expect(plan { $0.indexes[0].isUnique = true }.blocked.map(\.reason) == [.indexHas([])])
    }

    @Test func onlyAnOrdinaryIndexIsPlain() {
        let plain = TableRules.Index(name: "i", method: "btree", isUnique: true, parts: [.init("a"), .init("b")])
        #expect(plain.extras() == [])
        var others = [plain, plain, plain, plain, plain, plain]
        others[0].method = "gin"
        others[1].filter = "(a > 1)"
        others[2].included = ["c"]
        others[3].parts[1].options = "DESC"
        others[4].properties = ["NULLS NOT DISTINCT"]
        others[5].unknown = ["filter"]
        #expect(others.map { $0.extras() } == [["gin"], ["WHERE (a > 1)"], ["INCLUDE (c)"], ["DESC"], ["NULLS NOT DISTINCT"], nil])
        #expect(plain.extras(and: ["COMMENT 'x'"]) == ["COMMENT 'x'"])
    }

    /// Rows added to the form and not filled in used to be left out of the
    /// statements without a word.
    @Test func unfinishedRowsAreBlocked() {
        #expect(blockedReasons { $0.columns.append(ColumnDesign()) } == [.incomplete])
        #expect(blockedReasons { $0.indexes.append(IndexDesign(name: "idx_b")) } == [.incomplete])
        #expect(blockedReasons { $0.indexes.append(IndexDesign(columns: ["code"])) } == [.incomplete])
        #expect(blockedReasons { $0.foreignKeys.append(ForeignKeyDesign(column: "code")) } == [.incomplete])
        #expect(blockedReasons { $0.indexes[0].columns = [] } == [.incomplete])
    }

    /// PartiQL has no ALTER TABLE.
    @Test func anEngineWithoutSchemaStatementsBlocksEveryEdit() {
        #expect(blockedReasons(.dynamodb) { $0.columns.remove(at: 2) } == [.unsupportedEngine])
        #expect(plan(.dynamodb) { _ in } == SchemaChangePlan())
    }

    /// MySQL lists the primary key among the indexes, and DROP INDEX on it
    /// drops the key.
    @Test func mysqlPrimaryKeyIndexIsBlocked() {
        var table = original
        table.indexes = [IndexDesign(name: "PRIMARY", columns: ["id"], isUnique: true)]
        for edit in [
            { $0.indexes = [] }, { $0.indexes[0].name = "pk" }, { $0.indexes[0].columns = ["code"] },
        ] as [(inout TableDesign) -> Void] {
            var edited = table
            edit(&edited)
            let plan = DesignEditDiff.plan(original: table, edited: edited, driver: .mysql)
            #expect(plan.blocked.map(\.reason) == [.primaryKeyChanged])
            #expect(plan.changes.isEmpty)
        }
    }

    // MARK: Removed columns

    /// Left to the server, the index would vanish with the column on some
    /// engines and stop the statement on others.
    @Test(arguments: sqlEngines)
    func anIndexOrKeyOnARemovedColumnIsBlocked(driver: DriverID) {
        #expect(blockedReasons(driver) { $0.columns.remove(at: 2) } == [.usesRemovedColumn("code")])
        let plan = plan(driver) { design in
            design.columns.remove(at: 1)
            design.indexes = []
        }
        #expect(plan.blocked.map(\.subject) == [.foreignKey(original.foreignKeys[0].id)])
        #expect(plan.blocked.map(\.reason) == [.usesRemovedColumn("customer_id")])
    }

    /// A column removed and another added under its name is a new column, so
    /// the index has to be built on it.
    @Test func anIndexFollowsANameToANewColumn() {
        let plan = plan(.sqlserver) { design in
            design.columns.remove(at: 2)
            design.columns.append(ColumnDesign(name: "code", type: "int"))
        }
        let index = IndexSpec(name: "idx_a", columns: ["customer_id", "code"])
        #expect(plan.blocked.isEmpty)
        #expect(plan.rebuiltIndexes == ["idx_a"])
        #expect(plan.changes == [
            .dropIndex(Self.table, index),
            .dropColumn(Self.table, ColumnSpec(name: "code", type: "text")),
            .addColumn(Self.table, ColumnSpec(name: "code", type: "int")),
            .createIndex(Self.table, index),
        ])
    }

    /// The key goes first, by its name. PostgreSQL drops the index with the
    /// column.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func removingAColumnWithItsKeyAndIndex(driver: DriverID) {
        var table = original
        table.foreignKeys[0].constraintName = "fk"
        var edited = table
        edited.columns.remove(at: 1)
        edited.foreignKeys = []
        edited.indexes = []
        var changes: [SchemaChange] = [.dropForeignKey(Self.table, ForeignKeySpec(table.foreignKeys[0]))]
        if driver != .postgres {
            changes.append(.dropIndex(Self.table, IndexSpec(name: "idx_a", columns: ["customer_id", "code"])))
        }
        changes.append(.dropColumn(Self.table, ColumnSpec(name: "customer_id", type: "int")))
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: driver) == SchemaChangePlan(changes: changes))
    }

    /// `code` is only in the condition of an index and in a check.
    @Test(arguments: sqlEngines)
    func whatGoesWithARemovedColumnIsNamed(driver: DriverID) throws {
        var table = original
        table.indexes = [IndexDesign(name: "one_active", columns: ["customer_id"], isUnique: true)]
        table.dependents = [
            ColumnDependent(column: "code", kind: .uniqueIndex, name: "one_active", isCertain: false),
            ColumnDependent(column: "code", kind: .constraint, name: "short", isCertain: false, columns: ["code"]),
            ColumnDependent(column: "code", kind: .constraint, name: "pair", isCertain: false, columns: ["customer_id", "code"]),
            ColumnDependent(column: "customer_id", kind: .constraint, name: "pair", isCertain: false, columns: ["customer_id", "code"]),
        ]
        var edited = table
        edited.columns.remove(at: 2)
        let plan = DesignEditDiff.plan(original: table, edited: edited, driver: driver)
        #expect(plan.blocked.isEmpty)
        let uses = try #require(plan.columnUses.first)
        #expect(plan.columnUses.count == 1 && uses.table == Self.table && uses.column == "code")
        #expect(uses.dependents?.map(\.name) == ["one_active", "short", "pair"])
        let removed = uses.dependents?.filter { $0.outcome == .removed }.map(\.name)
        let expected: [String] = switch driver {
        case .postgres: ["one_active", "short", "pair"]
        case .mysql: ["short"]
        default: []
        }
        #expect(removed == expected)
        #expect(uses.dependents?.allSatisfy { $0.outcome != nil } == true)
        let change = try #require(plan.changes.first)
        #expect(plan.risks(of: change) == [.dataLoss(column: "code"), .columnUsed(uses)])
        // Another edit says nothing about it.
        edited = table
        edited.columns[2].name = "sku"
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: driver).columnUses.isEmpty)
    }

    /// MariaDB drops a check with the last of its columns, which one ALTER
    /// TABLE can do, and one that is written at a column with that column.
    @Test func aCheckOnMariaDBGoesWithTheLastOfItsColumns() throws {
        var table = original
        table.foreignKeys = []
        table.indexes = []
        let all = ["customer_id", "code"]
        table.dependents = [
            ColumnDependent(column: "customer_id", kind: .constraint, name: "pair", isCertain: false, columns: all),
            ColumnDependent(column: "code", kind: .constraint, name: "pair", isCertain: false, columns: all),
            ColumnDependent(column: "customer_id", kind: .constraint, name: "code", isCertain: false, columns: all, owners: ["code"]),
            ColumnDependent(column: "code", kind: .constraint, name: "code", outcome: .removed, columns: all, owners: ["code"]),
            ColumnDependent(column: "code", kind: .constraint, name: "hidden", isCertain: false),
        ]
        func uses(removing names: [String]) -> [String: [String]] {
            var edited = table
            edited.columns.removeAll { names.contains($0.name) }
            let plan = DesignEditDiff.plan(original: table, edited: edited, driver: .mysql)
            #expect(plan.blocked.isEmpty)
            var said: [String: [String]] = [:]
            for use in plan.columnUses {
                said[use.column] = (use.dependents ?? []).map { found in
                    let outcome = found.outcome.map { "\($0)" } ?? "open"
                    return "\(found.name) \(outcome)\(found.losesRule ? "" : ", no loss")"
                }
            }
            return said
        }
        #expect(uses(removing: ["customer_id"]) == ["customer_id": ["pair refused", "code refused"]])
        #expect(uses(removing: ["code"]) == ["code": ["pair refused", "code removed", "hidden unsettled"]])
        #expect(uses(removing: all) == [
            "customer_id": ["pair removed, no loss", "code removed, no loss"],
            "code": ["pair removed, no loss", "code removed, no loss", "hidden unsettled"],
        ])
    }

    /// What a statement or a refusal of the plan names is not named again.
    @Test func whatThePlanRemovesItselfIsNotNamedAgain() {
        var table = original
        var twice = ColumnDesign(name: "twice", type: "int")
        twice.definition = ColumnDefinition(name: "twice", type: "int", isNullable: true)
        twice.definition?.obstacle = .generated
        table.columns.append(twice)
        table.dependents = [
            ColumnDependent(column: "code", kind: .index, name: "idx_a", outcome: .removed),
            ColumnDependent(column: "code", kind: .generatedColumn, name: "twice", outcome: .refused),
        ]
        var edited = table
        edited.columns.remove(at: 2)
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: .postgres).columnUses.first?.dependents?.map(\.name) == ["twice"])
        edited.columns.removeAll { $0.name == "twice" }
        edited.indexes = []
        let postgres = DesignEditDiff.plan(original: table, edited: edited, driver: .postgres)
        #expect(postgres.columnUses.first?.dependents?.map(\.name) == ["idx_a"])
        let dropped = postgres.changes.compactMap { change -> String? in
            if case .dropColumn(_, let column) = change { column.name } else { nil }
        }
        #expect(dropped == ["twice", "code"])
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: .sqlserver).columnUses.isEmpty)
    }

    /// Its index has the name of the one that the edit removes.
    @Test func theIndexOfAPartitionIsNamedBesideThatOfTheTable() {
        var table = original
        var local = ColumnDependent(column: "code", kind: .index, name: "idx_a", outcome: .removed)
        local.table = "sales.orders_2026"
        table.dependents = [ColumnDependent(column: "code", kind: .index, name: "idx_a", outcome: .removed), local]
        var edited = table
        edited.columns.remove(at: 2)
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: .postgres).columnUses.first?.dependents == [local])
    }

    @Test func dependentsThatWereNotReadAreSaidToBeUnknown() {
        var table = original
        table.dependents = nil
        table.indexes = []
        var edited = table
        edited.columns.remove(at: 2)
        #expect(DesignEditDiff.plan(original: table, edited: edited, driver: .postgres).columnUses
            == [RemovedColumnUses(table: Self.table, column: "code", dependents: nil)])
    }

    /// A check added since would go unnamed. A view does not go at all.
    @Test func aCheckAddedMeanwhileIsAChangedTable() {
        var before = original, after = original
        after.dependents = [ColumnDependent(column: "code", kind: .other, name: "view v", outcome: .refused)]
        #expect(before.hasSameDefinition(as: after))
        after.dependents?.append(ColumnDependent(column: "code", kind: .constraint, name: "short", outcome: .removed))
        #expect(!before.hasSameDefinition(as: after))
        before.dependents = after.dependents
        #expect(before.hasSameDefinition(as: after))
    }

    // MARK: Inverses

    @Test(arguments: [
        SchemaChange.createTable(table, TableSpec(columns: [ColumnSpec(name: "a", type: "int")])),
        .dropTable(table, TableSpec(columns: [ColumnSpec(name: "a", type: "int")])),
        .addColumn(table, ColumnSpec(name: "a", type: "int")),
        .dropColumn(table, ColumnSpec(name: "a", type: "int")),
        .renameColumn(table, from: "a", to: "b"),
        .renameTable(table, to: "b"),
        .createIndex(table, IndexSpec(name: "i", columns: ["a"])),
        .dropIndex(table, IndexSpec(name: "i", columns: ["a"])),
        .renameIndex(table, from: "i", to: "j"),
        .addForeignKey(table, ForeignKeySpec(constraintName: "k", column: "a", referencedTable: "t", referencedColumn: "id")),
        .dropForeignKey(table, ForeignKeySpec(constraintName: "k", column: "a", referencedTable: "t", referencedColumn: "id")),
        .addKey(table, KeySpec(name: "u", columns: ["a"])),
        .dropKey(table, KeySpec(name: "u", columns: ["a"])),
        .addCheck(table, CheckSpec(name: "c", condition: "a > 0")),
        .dropCheck(table, CheckSpec(name: "c", condition: "a > 0")),
        .renameConstraint(table, from: "c", to: "d"),
    ])
    func everySchemaChangeHasInverse(change: SchemaChange) {
        #expect(change.inverse != change)
        #expect(change.inverse.inverse == change)
        // A renamed table is found by the name it has by then.
        let isRenamed = if case .renameTable = change { true } else { false }
        #expect((change.inverse.table == change.table) == !isRenamed)
    }

    // MARK: On a real SQLite database

    /// A rename on a column with a foreign key and an index, together with a
    /// column that takes the name of a removed one.
    @Test func renamesOnSQLiteKeepTheRows() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-rename-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))
        func run(_ sql: String) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }
        for sql in [
            "CREATE TABLE customers (id INTEGER PRIMARY KEY)",
            "INSERT INTO customers VALUES (7)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INT REFERENCES customers(id), old TEXT, note TEXT)",
            "CREATE INDEX idx_customer ON orders (customer_id)",
            "INSERT INTO orders VALUES (1, 7, 'gone', 'kept')",
        ] { _ = try await run(sql) }
        let ref = TableRef(name: "orders")
        let original = TableDesign(detail: try await session.connection.introspector.tableDetail(ref))
        var edited = original
        edited.columns.remove(at: 2)
        edited.columns[1].name = "Client_ID"
        edited.columns[2].name = "old"

        try await TableAlteration(original: original, edited: edited, driver: .sqlite).apply(on: session)

        #expect(try await run("SELECT id, Client_ID, old FROM orders") == [[.int(1), .int(7), .text("kept")]])
        let after = try await session.connection.introspector.tableDetail(ref)
        #expect(after.indexes.map(\.columns) == [["Client_ID"]])
        #expect(after.foreignKeys.map(\.column) == ["Client_ID"])
        // The design it was opened with no longer describes the table.
        await #expect(throws: TableChangedError.self) {
            try await TableAlteration(original: original, edited: edited, driver: .sqlite).apply(on: session)
        }

        // Only the case differs.
        let renamed = TableDesign(detail: after)
        var lowercased = renamed
        lowercased.columns[1].name = "client_id"
        try await TableAlteration(original: renamed, edited: lowercased, driver: .sqlite).apply(on: session)
        #expect(try await session.connection.introspector.tableDetail(ref).columns.map(\.name) == ["id", "client_id", "old"])
        await manager.close(session.id)
    }
}
