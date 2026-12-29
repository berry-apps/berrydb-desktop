import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// Designs that lose tables, the list of what was edited, and taking one edit
/// of it back.
@Suite("Design edits")
struct DesignEditTests {
    private static let engines: [DriverID] = [.postgres, .mysql, .sqlite, .sqlserver]

    private func table(_ name: String, columns: [String] = [], keys: [(String, String)] = []) -> TableDesign {
        let own = [ColumnDesign(name: "id", type: "int", isNullable: false, isPrimaryKey: true)]
        var table = TableDesign(
            name: name, columns: own + (columns + keys.map { $0.0 }).map { ColumnDesign(name: $0, type: "int") },
            foreignKeys: keys.map { ForeignKeyDesign(column: $0.0, referencedTable: $0.1, referencedColumn: "id") }
        )
        for place in table.foreignKeys.indices {
            table.foreignKeys[place].constraintName = "\(name)_\(table.foreignKeys[place].column)"
        }
        return table
    }

    private func plan(_ original: SchemaDesign, _ edited: SchemaDesign, _ driver: DriverID = .postgres) -> SchemaChangePlan {
        DesignEditDiff.plan(original: original, edited: edited, driver: driver)
    }

    private func steps(_ plan: SchemaChangePlan) -> [String] {
        plan.changes.map { change in
            switch change {
            case .createTable(let table, _): "create \(table.name)"
            case .dropTable(let table, _): "drop \(table.name)"
            case .renameTable(let table, let name): "rename \(table.name) to \(name)"
            case .addColumn(let table, let column): "add \(table.name).\(column.name)"
            case .dropColumn(let table, let column): "drop \(table.name).\(column.name)"
            case .renameColumn(let table, let from, let to): "rename \(table.name).\(from) to \(to)"
            case .dropIndex(let table, let index): "drop index \(table.name).\(index.name)"
            case .createIndex(let table, let index): "index \(table.name).\(index.name) on \(index.columns.joined(separator: ", "))"
            case .addForeignKey(let table, let key):
                "key \(table.name).\(key.pairs[0].column) -> \(key.referencedTable).\(key.pairs[0].referencedColumn)"
            case .dropForeignKey(let table, let key): "drop key \(table.name) -> \(key.referencedTable)"
            default: "\(change)"
            }
        }
    }

    // MARK: Removed tables

    @Test(arguments: engines)
    func theReferringTableIsDroppedFirst(driver: DriverID) {
        let tables = [table("a"), table("b", keys: [("a_id", "a")])]
        let original = SchemaDesign(tables: tables)
        let edited = SchemaDesign(tables: tables, dropped: Set(tables.map(\.id)))
        #expect(steps(plan(original, edited, driver)) == ["drop b", "drop a"])
        #expect(plan(original, edited, driver).blocked == [])
    }

    /// Without one of the keys neither table could go first.
    @Test func aCircleOfRemovedTablesLosesAKeyFirst() {
        let tables = [table("teams", keys: [("owner_id", "members")]), table("members", keys: [("team_id", "teams")])]
        let edited = SchemaDesign(tables: tables, dropped: Set(tables.map(\.id)))
        let done = steps(plan(SchemaDesign(tables: tables), edited))
        #expect(done.count == 3)
        #expect(done.first?.hasPrefix("drop key") == true)
        #expect(Set(done.dropFirst()) == ["drop teams", "drop members"])
    }

    /// A key of a removed table can need an index of the table it refers to,
    /// so tables go before indexes.
    @Test func tablesGoBeforeIndexesAndColumns() {
        var parent = table("p", columns: ["code"])
        parent.indexes = [IndexDesign(name: "u", columns: ["code"], isUnique: true)]
        var child = table("c", keys: [("p_code", "p")])
        child.foreignKeys[0].referencedColumn = "code"
        var edited = parent
        edited.indexes = []
        edited.columns.removeLast()
        let made = plan(SchemaDesign(tables: [parent, child]), SchemaDesign(tables: [edited, child], dropped: [child.id]), .mysql)
        #expect(steps(made) == ["drop c", "drop index p.u", "drop p.code"])
    }

    @Test(arguments: engines)
    func aTableMissingFromTheEditedCopyIsNotDropped(driver: DriverID) {
        let tables = [table("a"), table("b")]
        #expect(plan(SchemaDesign(tables: tables), SchemaDesign(tables: [tables[0]]), driver).changes == [])
    }

    @Test(arguments: engines)
    func aKeyToARemovedTableIsBlocked(driver: DriverID) {
        let (parent, child) = (table("p"), table("c", keys: [("p_id", "p")]))
        let original = SchemaDesign(tables: [parent, child])
        let kept = plan(original, SchemaDesign(tables: [parent, child], dropped: [parent.id]), driver)
        #expect(kept.blocked.map(\.reason) == [.referencesDroppedTable("p")])
        // A new table is refused the same way.
        let new = table("n", keys: [("p_id", "p")])
        let created = plan(SchemaDesign(tables: [parent]), SchemaDesign(tables: [parent, new], dropped: [parent.id]), driver)
        #expect(created.blocked.map(\.reason) == [.referencesDroppedTable("p")])
    }

    @Test func aNewTableTakesTheNameOfARemovedOne() {
        let (old, new) = (table("p"), table("p", columns: ["x"]))
        let child = table("c", columns: ["p_id"])
        var edited = child
        edited.foreignKeys = [ForeignKeyDesign(column: "p_id", referencedTable: "p", referencedColumn: "id")]
        let made = plan(SchemaDesign(tables: [old, child]), SchemaDesign(tables: [new, edited], dropped: [old.id]))
        #expect(steps(made) == ["drop p", "create p", "key c.p_id -> p.id"])
        #expect(made.blocked == [])
    }

    /// A plan keeps only the tables that `DesignEditDiff.edits` names. An edit
    /// of a part that it does not know is dropped without a word, so a new
    /// part has to be known there, and in `carried`, `adopt` and `SchemaRun`
    /// too, before it is added here.
    ///
    /// `placement`, `wording`, `attributes`, `options` and `writtenKeys` are
    /// set only for the script between two schemas. The designer leaves them
    /// empty, so `carried` has none of them to take over.
    @Test func everyPartOfADesignIsKnown() {
        func parts(_ design: Any) -> Set<String> {
            var names: Set<String> = []
            for child in Mirror(reflecting: design).children { names.insert(child.label ?? "") }
            return names
        }
        #expect(parts(TableDesign()) == [
            "id", "name", "database", "catalog", "columns", "indexes", "foreignKeys", "keys", "checks", "dependents", "rebuildSource",
            "options", "writtenKeys",
        ])
        #expect(parts(ColumnDesign()) == ["id", "name", "type", "isNullable", "isPrimaryKey", "defaultValue", "definition", "placement"])
        #expect(parts(IndexDesign()) == ["id", "name", "columns", "isUnique", "extras", "constraint", "wording"])
        #expect(parts(CheckDesign()) == ["id", "name", "condition", "ownColumn", "extras", "obstacle", "attributes", "isRead"])
        #expect(parts(ForeignKeyDesign()) == [
            "id", "constraintName", "pairs", "referencedSchema", "referencedTable", "onDelete", "onUpdate", "match", "attributes",
            "obstacle", "isReadWhole",
        ])
    }

    @Test func removingATableRemovesTheKeysToIt() {
        let (parent, child) = (table("p"), table("c", keys: [("p_id", "p"), ("c_id", "c")]))
        let original = SchemaDesign(tables: [parent, child])
        let edited = original.removing(table: parent.id, of: original)
        #expect(steps(plan(original, edited)) == ["drop key c -> p", "drop p"])
        // SQLite drops a key only by a copy, for which this has no text.
        #expect(plan(original, edited, .sqlite).blocked.map(\.reason) == [.foreignKeyRemoved])
        let back = edited.taking(back: DesignEdit(subject: .table, kind: .removed, name: "p"), of: parent.id, from: original)
        #expect(back == original)
    }

    @Test func removingANewTableOnlyTakesItOut() {
        let (parent, child) = (table("p"), table("c", keys: [("p_id", "p")]))
        let original = SchemaDesign(tables: [])
        let edited = SchemaDesign(tables: [parent, child]).removing(table: parent.id, of: original)
        #expect(edited.dropped == [])
        #expect(edited.tables.map(\.name) == ["c"])
        #expect(edited.tables[0].foreignKeys == [])
    }

    // MARK: Keys and checks

    /// Each edit is named, taken back by itself, and kept on a later reading
    /// in which the elements have other ids.
    @Test func checksAndConstraintsAreEditsOfTheirOwn() throws {
        var before = table("t", columns: ["a", "b"])
        before.keys = KeyFacts(primaryKey: KeySpec(name: "t_pkey", columns: ["id"], isPrimary: true))
        before.checks = ["one", "two"].map { CheckDesign(name: $0, condition: "a > 0") }
        before.indexes = [IndexDesign(name: "u", columns: ["a"], isUnique: true)]
        before.indexes[0].constraint = IndexConstraint(kind: .unique)
        var after = before
        after.checks?[0].condition = "a > 1"
        after.checks?.remove(at: 1)
        after.checks?.append(CheckDesign(name: "new", condition: "b > 0"))
        after.columns[1].isPrimaryKey = true
        let (original, edited) = (SchemaDesign(tables: [before]), SchemaDesign(tables: [after]))
        let edits = try #require(DesignEditDiff.edits(original: original, edited: edited, driver: .postgres)[before.id])
        #expect(edits.map(\.kind) == [.changed, .changed, .added, .removed])
        #expect(edits.dropFirst().map(\.name) == ["one", "new", "two"])
        var back = edited
        for edit in edits { back = back.taking(back: edit, of: before.id, from: original) }
        #expect(DesignEditDiff.edits(original: original, edited: back, driver: .postgres).isEmpty)
        #expect(Set((back.tables[0].checks ?? []).map(\.id)) == Set((before.checks ?? []).map(\.id)))

        var reading = before
        reading.checks = ["one", "two", "theirs"].map { CheckDesign(name: $0, condition: "a > 0") }
        let result = after.rebased(from: before, onto: reading, driver: .postgres)
        #expect(result.design.checks?.map(\.name) == ["one", "theirs", "new"])
        #expect(result.design.checks?.first?.condition == "a > 1")
        let left = DesignEditDiff.edits(
            original: SchemaDesign(tables: [result.original]), edited: SchemaDesign(tables: [result.design]), driver: .postgres
        )
        #expect(left[before.id]?.map(\.name) == edits.map(\.name))
    }

    /// Somebody else gave it another name.
    @Test func anotherNameOfThePrimaryKeyIsShown() {
        var before = table("t")
        before.keys = KeyFacts(primaryKey: KeySpec(name: "old", columns: ["id"], isPrimary: true))
        var now = before
        now.keys?.primaryKey?.name = "new"
        let found = before.differences(in: now, driver: .postgres)
        #expect(found == [DesignEdit(subject: .primaryKey, kind: .changed, name: "new", formerName: "old")])
    }

    // MARK: Columns of other tables

    /// The key was made before its target got another name.
    @Test func aNewKeyFollowsARenamedColumnOfItsTarget() throws {
        let (parent, child) = (table("p", columns: ["code"]), table("c", columns: ["p_code"]))
        var tables = [parent, child]
        tables[1].foreignKeys = [ForeignKeyDesign(column: "p_code", referencedTable: "p", referencedColumn: "code")]
        tables[0].columns[1].name = "sku"
        let original = SchemaDesign(tables: [parent, child])
        #expect(steps(plan(original, SchemaDesign(tables: tables))) == ["rename p.code to sku", "key c.p_code -> p.sku"])
        let new = SchemaDesign(tables: [tables[0], table("n", columns: ["p_code"])].map { table in
            var table = table
            if table.name == "n" { table.foreignKeys = tables[1].foreignKeys }
            return table
        })
        let created = plan(SchemaDesign(tables: [parent]), new)
        #expect(steps(created) == ["rename p.code to sku", "create n", "key n.p_code -> p.sku"])
    }

    /// What is shown of a design has the new names everywhere.
    @Test func aSettledDesignHasTheFinalNames() {
        var parent = table("p", columns: ["code"])
        parent.indexes = [IndexDesign(name: "i", columns: ["code"])]
        var child = table("c", keys: [("p_code", "p")])
        child.foreignKeys[0].referencedColumn = "code"
        let original = SchemaDesign(tables: [parent, child])
        var edited = original
        edited.tables[0].name = "parents"
        edited.tables[0].columns[1].name = "sku"
        var new = table("n", columns: ["p_code"])
        new.foreignKeys = [ForeignKeyDesign(column: "p_code", referencedTable: "p", referencedColumn: "code")]
        edited.tables.append(new)
        let settled = edited.settled(from: original, driver: .postgres)
        #expect(settled.tables[0].indexes[0].columns == ["sku"])
        #expect(settled.tables[1].foreignKeys[0].referencedTable == "parents")
        #expect(settled.tables[1].foreignKeys[0].referencedColumn == "sku")
        #expect(settled.tables[2].foreignKeys[0].referencedTable == "parents")
        #expect(settled.tables[2].foreignKeys[0].referencedColumn == "sku")
    }

    /// A diagram draws the settled design, and the names of columns that it
    /// read. Both have to be those of the statements, also where a new column
    /// takes the old name or a key is written in another case.
    @Test(arguments: [false, true])
    func whatIsDrawnHasTheNamesOfTheStatements(isNameTaken: Bool) throws {
        let (parent, child) = (table("p", columns: ["code"]), table("c", columns: ["p_code"]))
        var tables = [parent, child]
        tables[0].columns[1].name = "sku"
        if isNameTaken { tables[0].columns.append(ColumnDesign(name: "code", type: "int")) }
        tables[1].foreignKeys = [ForeignKeyDesign(column: "p_code", referencedTable: "p", referencedColumn: "CODE")]
        let original = SchemaDesign(tables: [parent, child]), edited = SchemaDesign(tables: tables)
        let expected = isNameTaken ? "code" : "sku"
        #expect(steps(plan(original, edited)).last == "key c.p_code -> p.\(expected)")
        #expect(edited.settled(from: original, driver: .postgres).tables[1].foreignKeys[0].referencedColumn == expected)
        // What was read means the column that had the name then.
        #expect(TableDesign.name("CODE", from: parent, in: tables[0]) == "sku")
    }

    /// Two columns that swap their names, and a table with another name: all
    /// of it ran, and the key is still to come.
    @Test func aKeyFollowsWhatRanBeforeIt() {
        var key = ForeignKeyDesign(column: "a", referencedTable: "p", referencedColumn: "a")
        key.pairs.append(.init(column: "b", referencedColumn: "b"))
        let child = table("c", columns: ["a", "b"])
        let renamed = TableRef(name: "q")
        let after = key.following([
            .renameTable(TableRef(name: "p"), to: "q"), .renameColumn(renamed, from: "a", to: "b"), .renameColumn(renamed, from: "b", to: "a"),
        ], in: child)
        #expect(after.id == key.id && after.referencedTable == "q")
        #expect(after.pairs == [.init(column: "a", referencedColumn: "b"), .init(column: "b", referencedColumn: "a")])
    }

    /// The server keeps such a key by itself.
    @Test func aKeptKeyToARenamedColumnIsNoChange() {
        let (parent, child) = (table("p"), table("c", keys: [("p_id", "p")]))
        var edited = parent
        edited.columns[0].name = "key"
        let original = SchemaDesign(tables: [parent, child])
        let made = plan(original, SchemaDesign(tables: [edited, child]))
        #expect(steps(made) == ["rename p.id to key"])
        #expect(DesignEditDiff.edits(original: original, edited: SchemaDesign(tables: [edited, child]), driver: .postgres)[child.id] == nil)
    }

    @Test func aKeyToARemovedColumnIsBlockedUntilTheColumnIsBack() throws {
        var child = table("c", keys: [("p_code", "p")])
        child.foreignKeys[0].referencedColumn = "code"
        let parent = table("p", columns: ["code"])
        var edited = parent
        edited.columns.removeLast()
        let original = SchemaDesign(tables: [parent, child])
        let design = SchemaDesign(tables: [edited, child])
        let blocked = DesignEditDiff.blocked(original: original, edited: design, driver: .postgres)
        #expect(blocked[child.id]?.map(\.reason) == [.usesRemovedColumn("code")])
        #expect(blocked[parent.id] == nil)
        let edit = try #require(blocked[child.id]?.first)
        #expect(design.taking(back: edit, of: child.id, from: original) == original)
    }

    /// The key means the table that had the name when it was read, and says
    /// nothing about the columns of the one that takes it.
    @Test func aKeyToARemovedTableIsNotOneToTheTableThatTakesItsName() {
        let (parent, other, child) = (table("p"), table("q"), table("c", keys: [("p_id", "p")]))
        var renamed = other
        renamed.name = "p"
        renamed.columns = [ColumnDesign(name: "code", type: "int")]
        let original = SchemaDesign(tables: [parent, other, child])
        let edited = SchemaDesign(tables: [renamed, child], dropped: [parent.id])
        let blocked = DesignEditDiff.blocked(original: original, edited: edited, driver: .postgres)
        #expect(blocked[child.id]?.map(\.reason) == [.referencesDroppedTable("p")])
    }

    /// Seen from the list of edits as from the plan: the key goes on with the
    /// column that had the name, and nobody edited it.
    @Test func aKeyIsNotEditedWhenAnotherColumnTakesTheNameOfItsTarget() {
        let parent = table("p"), child = table("c", keys: [("p_id", "p")])
        var edited = parent
        edited.columns[0].name = "old_id"
        edited.columns.append(ColumnDesign(name: "id", type: "int"))
        let original = SchemaDesign(tables: [parent, child])
        let design = SchemaDesign(tables: [edited, child])
        #expect(DesignEditDiff.edits(original: original, edited: design, driver: .postgres)[child.id] == nil)
        let settled = design.settled(from: original, driver: .postgres)
        #expect(settled.tables[1].foreignKeys[0].referencedColumn == "old_id")
    }

    @Test func removingAColumnRemovesWhatIsOnlyOnIt() {
        var parent = table("p", columns: ["code", "kind"])
        parent.indexes = [IndexDesign(name: "one", columns: ["code"]), IndexDesign(name: "two", columns: ["code", "kind"])]
        var child = table("c", keys: [("p_code", "p")])
        child.foreignKeys[0].referencedColumn = "code"
        let original = SchemaDesign(tables: [parent, child])
        let code = parent.columns[1]
        let edited = original.removing(column: code.id, of: parent.id, from: original)
        #expect(edited.tables[0].indexes.map(\.name) == ["two"])
        #expect(edited.tables[1].foreignKeys == [])
        // The index on two columns has to be decided on.
        #expect(plan(original, edited).blocked.map(\.reason) == [.usesRemovedColumn("code")])
        let back = edited.taking(back: DesignEdit(subject: .column(code.id), kind: .removed, name: "code"), of: parent.id, from: original)
        #expect(back == original)
    }

    // MARK: The list of edits

    /// Each kind of edit by itself, with the subject it is listed under.
    @Test(arguments: engines)
    func everyEditIsListedAndCanBeTakenBack(driver: DriverID) throws {
        var parent = table("p", columns: ["code"])
        parent.indexes = [IndexDesign(name: "i", columns: ["code"])]
        let original = SchemaDesign(tables: [parent, table("c", keys: [("p_id", "p")])])
        let changes: [(inout SchemaDesign) -> Void] = [
            { $0.tables[0].name = "parents" },
            { $0.tables[0].columns.append(ColumnDesign(name: "x", type: "int")) },
            { $0.tables[0].columns[1].name = "sku" },
            { $0.tables[0].columns[1].isNullable = false },
            { $0.tables[0].indexes.removeAll() },
            { $0.tables[0].indexes[0].isUnique = true },
            { $0.tables[0].indexes.append(IndexDesign(name: "j", columns: ["id", "code"])) },
            { $0.tables[1].foreignKeys.removeAll() },
            { $0.tables[1].foreignKeys[0].onDelete = .cascade },
            { $0.tables.append(TableDesign(name: "n", columns: [ColumnDesign(name: "id", type: "int")])) },
            { $0.dropped = [$0.tables[1].id] },
        ]
        for (number, change) in changes.enumerated() {
            var edited = original
            change(&edited)
            let edits = DesignEditDiff.edits(original: original, edited: edited, driver: driver)
            let (id, list) = try #require(edits.first, "change \(number)")
            #expect(edits.count == 1 && list.count == 1, "change \(number)")
            // An edit is either a change or a reason why there is none.
            let made = plan(original, edited, driver)
            #expect(!made.changes.isEmpty || !made.blocked.isEmpty, "change \(number)")
            #expect(edited.taking(back: list[0], of: id, from: original) == original, "change \(number)")
        }
        #expect(DesignEditDiff.edits(original: original, edited: original, driver: driver).isEmpty)
        #expect(plan(original, original, driver).changes.isEmpty)
    }

    @Test func aRenameIsOneEditWithBothNames() {
        let original = SchemaDesign(tables: [table("usr", columns: ["nme"])])
        var edited = original
        edited.tables[0].name = "users"
        edited.tables[0].columns[1].name = "name"
        let edits = DesignEditDiff.edits(original: original, edited: edited, driver: .postgres)[original.tables[0].id]
        #expect(edits?.map(\.kind) == [.changed, .changed])
        #expect(edits?.map(\.formerName) == ["usr", "nme"])
        #expect(steps(plan(original, edited)) == ["rename usr to users", "rename users.nme to name"])
    }

    /// What was made for a new column goes with it.
    @Test func takingBackAColumnTakesItsKeyAndIndexBack() {
        let original = SchemaDesign(tables: [table("p"), table("c")])
        var edited = original
        let column = ColumnDesign(name: "p_id", type: "int")
        edited.tables[1].columns.append(column)
        edited.tables[1].indexes = [IndexDesign(name: "i", columns: ["p_id"])]
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "p_id", referencedTable: "p", referencedColumn: "id")]
        let edit = DesignEdit(subject: .column(column.id), kind: .added, name: "p_id")
        #expect(edited.taking(back: edit, of: original.tables[1].id, from: original) == original)
    }

    /// The key was made after the rename, by the new names.
    @Test func takingBackARenameTakesNewKeysAlong() {
        let original = SchemaDesign(tables: [table("p"), table("c", columns: ["p_id"])])
        var edited = original
        edited.tables[0].name = "parents"
        edited.tables[0].columns[0].name = "key"
        edited.tables[1].foreignKeys = [ForeignKeyDesign(column: "p_id", referencedTable: "parents", referencedColumn: "key")]
        let column = original.tables[0].columns[0].id
        let id = original.tables[0].id
        edited = edited.taking(back: DesignEdit(subject: .column(column), kind: .changed, name: "key", formerName: "id"), of: id, from: original)
        edited = edited.taking(back: DesignEdit(subject: .table, kind: .changed, name: "parents", formerName: "p"), of: id, from: original)
        #expect(edited.tables[0] == original.tables[0])
        #expect(edited.tables[1].foreignKeys.map(\.referencedTable) == ["p"])
        #expect(edited.tables[1].foreignKeys.map(\.referencedColumn) == ["id"])
    }

    // MARK: A table that changed meanwhile

    /// The same table read again: other ids, nothing else.
    private func readAgain(_ table: TableDesign, _ change: (inout TableDesign) -> Void = { _ in }) -> TableDesign {
        var again = TableDesign(name: table.name, database: table.database, catalog: table.catalog)
        again.columns = table.columns.map { column in
            var copy = column
            copy.id = UUID()
            return copy
        }
        again.indexes = table.indexes.map { index in
            var copy = index
            copy.id = UUID()
            return copy
        }
        again.foreignKeys = table.foreignKeys.map { key in
            var copy = key
            copy.id = UUID()
            return copy
        }
        change(&again)
        return again
    }

    @Test func theDifferenceOfTwoReadingsIsNamed() {
        let original = table("p", columns: ["code", "kind"])
        #expect(original.differences(in: readAgain(original), driver: .postgres) == nil)
        let changed = readAgain(original) {
            $0.columns[1].type = "bigint"
            $0.columns.remove(at: 2)
            $0.columns.append(ColumnDesign(name: "note", type: "text"))
        }
        let differences = original.differences(in: changed, driver: .postgres) ?? []
        #expect(differences.map(\.kind) == [.changed, .added, .removed])
        #expect(differences.map(\.name) == ["code", "note", "kind"])
    }

    @Test func whatADesignDoesNotShowIsStillADifference() {
        var original = table("p", columns: ["code"])
        original.indexes = [IndexDesign(name: "i", columns: ["code"])]
        let filtered = readAgain(original) { $0.indexes[0].extras = ["WHERE code > 1"] }
        #expect(original.differences(in: filtered, driver: .postgres) == [])
    }

    @Test func editsGoOnWithTheNewReading() throws {
        var original = table("p", columns: ["code", "kind", "old"], keys: [("q_id", "q")])
        original.indexes = [IndexDesign(name: "i", columns: ["code"])]
        var edited = original
        edited.columns[1].name = "sku"
        edited.columns.remove(at: 3)
        edited.columns.append(ColumnDesign(name: "x", type: "int"))
        edited.indexes.append(IndexDesign(name: "j", columns: ["sku", "x"]))
        let current = readAgain(original) {
            $0.columns[1].type = "bigint"
            $0.columns.append(ColumnDesign(name: "note", type: "text"))
        }
        let (now, design) = edited.rebased(from: original, onto: current, driver: .postgres)
        // Everything keeps the id it has on screen.
        #expect(now.id == original.id)
        #expect(now.columns.prefix(4).map(\.id) == original.columns.prefix(4).map(\.id))
        #expect(design.columns.map(\.name) == ["id", "sku", "kind", "q_id", "note", "x"])
        // The type somebody else gave it stays.
        #expect(design.columns[1].type == "bigint")
        let plan = DesignEditDiff.plan(original: now, edited: design, driver: .postgres)
        #expect(steps(plan) == ["drop p.old", "rename p.code to sku", "add p.x", "index p.j on sku, x"])
        #expect(plan.blocked == [])
    }

    /// After a failure half way, or when somebody else did the same.
    @Test func whatIsThereByNowIsDone() {
        let original = table("p", columns: ["code"])
        var edited = original
        edited.columns[1].name = "sku"
        edited.columns.append(ColumnDesign(name: "x", type: "INTEGER"))
        let current = readAgain(original) {
            $0.columns[1].name = "sku"
            $0.columns.append(ColumnDesign(name: "x", type: "int"))
        }
        let (now, design) = edited.rebased(from: original, onto: current, driver: .mysql)
        #expect(now == design)
        #expect(design.columns.map(\.id) == edited.columns.map(\.id))
    }

    /// The index would leave the plan, although no query uses what is there.
    @Test(arguments: [false, true])
    func anIncompleteIndexIsNotThePlannedOne(isIncomplete: Bool) {
        let original = table("p", columns: ["code"])
        var edited = original
        edited.indexes = [IndexDesign(name: "i", columns: ["code"])]
        let current = readAgain(original) {
            $0.indexes = [IndexDesign(name: "i", columns: ["code"])]
            $0.indexes[0].extras = isIncomplete ? ["INVALID"] : []
        }
        let (now, design) = edited.rebased(from: original, onto: current, driver: .postgres)
        #expect((now == design) != isIncomplete)
        #expect(design.indexes.contains { $0.id == edited.indexes[0].id })
        #expect(design.indexes.count == (isIncomplete ? 2 : 1))
    }

    @Test func anEditOfWhatIsGoneIsDropped() {
        let original = table("p", columns: ["code"], keys: [("q_id", "q")])
        var edited = original
        edited.columns[1].name = "sku"
        edited.indexes = [IndexDesign(name: "i", columns: ["code"])]
        edited.foreignKeys[0].onDelete = .cascade
        let current = readAgain(original) {
            $0.columns.removeAll { $0.name != "id" }
            $0.foreignKeys = []
        }
        let (now, design) = edited.rebased(from: original, onto: current, driver: .postgres)
        #expect(design.columns.map(\.name) == ["id"])
        #expect(design.indexes == [])
        #expect(design.foreignKeys == [])
        #expect(now == design)
    }
}
