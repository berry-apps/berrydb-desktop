import BerryCore
import BerryDriverKit
import Foundation

/// What holds back Apply in the table designer.
struct AlterationReview: Equatable {
    /// Edits that cannot be applied. Applying the rest would leave a table
    /// that differs from the one on screen.
    var blocked: [BlockedEdit] = []
    /// Tables that are deleted with their rows.
    var droppedTables: [String] = []
    /// Columns whose values are deleted, by the name they have in the table.
    var droppedColumns: [String] = []
    /// Columns whose values are converted, by the name they get.
    var convertedColumns: [String] = []
    /// The table gets another name while its open grid holds edits, which are
    /// written for the old one.
    var unsavedGrid: String?
    /// What else uses the columns of `droppedColumns`.
    var columnUses: [RemovedColumnUses] = []

    /// Whether Apply may run once the columns in `acknowledged` and in
    /// `conversions` and the tables in `tables` are ticked.
    func allowsApply(acknowledging acknowledged: Set<String>, conversions: Set<String> = [], tables: Set<String> = []) -> Bool {
        guard blocked.isEmpty, unsavedGrid == nil, tables.isSuperset(of: droppedTables) else { return false }
        return acknowledged.isSuperset(of: droppedColumns) && conversions.isSuperset(of: convertedColumns)
    }
}

extension AlterationReview {
    init(plan: SchemaChangePlan) {
        self.init(
            blocked: plan.blocked,
            droppedTables: plan.changes.compactMap { change in
                if case .dropTable(let table, _) = change { table.name } else { nil }
            },
            droppedColumns: plan.changes.compactMap { change in
                if case .dropColumn(_, let column) = change { column.name } else { nil }
            },
            convertedColumns: plan.convertedColumns.sorted(),
            columnUses: plan.columnUses
        )
    }
}

extension AlterationReview {
    /// What to say beside the tick for one of `droppedColumns`.
    func notes(ofRemoving column: String) -> [String] {
        columnUses.filter { $0.column == column }.flatMap { removedColumnNotes($0, column: column) }
    }
}

extension AlterationReview {
    /// What to do before the edits can be reviewed, when all they wait for is
    /// a tick. Edits that cannot be applied say so themselves, and ticking
    /// would not help while there are any.
    func missingTicks(
        acknowledging acknowledged: Set<String>, conversions: Set<String>, bundle: Bundle = berryModuleBundle
    ) -> String? {
        guard blocked.isEmpty, unsavedGrid == nil, !allowsApply(acknowledging: acknowledged, conversions: conversions) else { return nil }
        return String(localized: "To go on, tick each column whose data is deleted or converted.", bundle: bundle)
    }
}

/// Why no statement can be written for a design yet.
func designErrorMessage(_ error: TableDesign.ValidationError, bundle: Bundle = berryModuleBundle) -> String {
    switch error {
    case .nameMissing: String(localized: "Table name is required", bundle: bundle)
    case .noColumns: String(localized: "At least one column is required", bundle: bundle)
    case .duplicateColumns: String(localized: "Two columns have the same name", bundle: bundle)
    }
}

/// Why the edit cannot be applied and, where the reader can do something
/// other than undo it, what that is. `bundle` holds the translations; tests
/// pass a single language's.
func blockedEditMessage(_ edit: BlockedEdit, bundle: Bundle = berryModuleBundle) -> String {
    let name = edit.name
    func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }

    switch edit.reason {
    case .unsupportedEngine:
        return text("This database has no statements for changing a table.")
    case .tableMoved:
        return text("Moving a table to another schema isn't supported here.")
    case .tableRenamed:
        return text("Renaming a table isn't offered on libSQL: it isn't certain that the foreign keys and views of other tables would follow.")
    case .incomplete:
        return switch edit.subject {
        case .table, .column: text("A column has no name. Fill it in or remove the row.")
        case .index: text("An index needs a name and at least one column. Fill them in or remove the row.")
        case .foreignKey: text("A foreign key needs a column, a referenced table and a referenced column. Fill them in or remove the row.")
        case .primaryKey, .check: text("A check needs a condition without comments and with matching parentheses, and an existing check its name.")
        }
    case .typeChanged:
        return text("Changing the type of column \"\(name)\" isn't supported yet.")
    case .nullabilityChanged:
        return text("Changing whether column \"\(name)\" allows NULL isn't supported yet.")
    case .defaultChanged:
        return text("Changing the default of column \"\(name)\" isn't supported yet.")
    case .typeMissing:
        return text("Column \"\(name)\" needs a type.")
    case .columnIsGenerated:
        return text("The server computes column \"\(name)\", so its type, NULL rule and default can't be changed here.")
    case .columnUnreadable:
        return text("The server did not give the whole definition of column \"\(name)\", so a change could lose a part of it.")
    case .columnHas(let attribute) where edit.sqlMode != nil:
        return text("Column \"\(name)\" can't be changed here without changing more than its definition: \(attribute). Take the mode out of the session in the editor, then open the table again.")
    case .columnHas(let attribute):
        return text("Column \"\(name)\" can't be changed here without changing more than its definition: \(attribute).")
    case .checkNamesColumn:
        return text("A check of column \"\(name)\" uses its name. Apply the new name first, then the other changes.")
    case .columnKept(let holder):
        return text("The server does not remove column \"\(name)\" while it has this, which can't be taken off here: \(holder).")
    case .primaryKeyChanged:
        if case .index = edit.subject {
            return text("Index \"\(name)\" belongs to the primary key. Change the key with the PK boxes of the columns.")
        }
        return text("Changing the primary key (\"\(name)\") isn't supported yet.")
    case .renameCycle(let names):
        let list = names.joined(separator: ", ")
        return text("These take each other's names, which can't be done in one step here: \(list). Rename one of them to a free name first.")
    case .indexHas(let properties):
        let list = properties.joined(separator: ", ")
        return properties.isEmpty
            ? text("The server did not give the whole definition of index \"\(name)\", so building it again here could lose a part of it.")
            : text("Index \"\(name)\" can't be built again here as it is: \(list). To go on without that, remove it and add a new one.")
    case .indexRenamed:
        return text("This database can't rename index \"\(name)\". Remove it and add an index with the new name.")
    case .usesRemovedColumn(let column):
        return switch edit.subject {
        case .foreignKey: text("The foreign key on \"\(name)\" uses column \"\(column)\", which is being removed. Remove the whole key too, or change its columns.")
        case .table, .column, .index, .primaryKey, .check: text("Index \"\(name)\" uses column \"\(column)\", which is being removed. Remove or change the index too.")
        }
    case .referencesDroppedTable(let table):
        return text("The foreign key on \"\(name)\" refers to table \"\(table)\", which is being removed. Remove the key too, or keep the table.")
    case .foreignKeyAdded:
        return text("This database can't add a foreign key to an existing table.")
    case .foreignKeyChanged:
        return text("This database can't change the foreign key on \"\(name)\" of an existing table.")
    case .foreignKeyRemoved:
        return text("This database can't remove the foreign key on \"\(name)\" from an existing table.")
    case .foreignKeyUnread:
        return text("The server did not give the name, the target or a rule of the foreign key on \"\(name)\", so it can't be changed or removed here.")
    case .foreignKeyHas(let attribute):
        return text("The foreign key on \"\(name)\" can't be added again as it is: \(attribute). It can be removed.")
    case .keyUnread:
        return text("The server did not give the whole primary key or the foreign keys that refer to this table, so \"\(name)\" can't be changed here.")
    case .keyHas(let properties):
        let list = properties.joined(separator: ", ")
        return text("The primary key \"\(name)\" can't be made again here as it is: \(list).")
    case .keyReferenced(let tables):
        let list = tables.joined(separator: ", ")
        return text("Foreign keys of these tables refer to \"\(name)\": \(list). Remove them there first.")
    case .numbersRows(let column):
        return text("Column \"\(column)\" is AUTO_INCREMENT and needs a key that begins with it. Keep it first in the primary key, or add an index on it.")
    case .exclusionConstraint:
        return text("Index \"\(name)\" belongs to an exclusion constraint, which can't be changed here.")
    case .checkUnread:
        return text("The server did not give the text of the check \"\(name)\", so it can't be changed or removed here.")
    case .checkOfColumn:
        return text("The check of column \"\(name)\" is a part of the column and can't be changed here.")
    case .checkHas(let properties) where edit.sqlMode != nil:
        let list = properties.joined(separator: ", ")
        return text("The check \"\(name)\" can't be made again here as it is: \(list). It can be removed. To change it, take the mode out of the session in the editor, then open the table again.")
    case .checkHas(let properties):
        let list = properties.joined(separator: ", ")
        return text("The check \"\(name)\" can't be made again here as it is: \(list). It can be removed.")
    case .tableIsVirtual:
        return text("SQLite would have to copy the table for this change. This is a virtual table or a part of one, which can't be copied.")
    case .tableUnreadable:
        return text("SQLite would have to copy the table for this change. BerryDB can't read the whole definition of this table, so the copy could lose a part of it.")
    case .temporaryObject:
        return text("SQLite would have to copy the table for this change. A temporary table, view or trigger of this connection belongs to it or has its name. Remove that first.")
    case .numbersItself(let column):
        return text("SQLite numbers new rows with column \"\(column)\" because it is the INTEGER PRIMARY KEY. After this change it would stop.")
    case .usesNewColumn(let column):
        return text("Column \"\(column)\" is new here, and a key can't use it in the same step. Apply the new column first, then the key.")
    case .usesTakenName(let table):
        return text("Names of \"\(table)\" change places in the same step, so the foreign key on \"\(name)\" could lead to the wrong one. Apply the new names first, then the key.")
    case .removedBesideCopy:
        return text("SQLite has to copy another table for this plan, and can't check meanwhile whether rows still refer to \"\(name)\". Apply the other changes first, then remove this table.")
    }
}

/// What becomes of the objects that use a removed column, and what that means
/// for the table. `column` is what the text calls the column.
func removedColumnNotes(_ uses: RemovedColumnUses, column: String, bundle: Bundle = berryModuleBundle) -> [String] {
    func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
    guard let dependents = uses.dependents else {
        return [text("The server did not say which indexes, checks and other objects use column \"\(column)\". They may be removed with it.")]
    }
    func titles(_ outcome: ColumnDependent.Outcome, isCertain: Bool) -> String? {
        let some = dependents.filter { $0.outcome == outcome && $0.isCertain == isCertain }
        return some.isEmpty ? nil : dependentTitles(some, bundle: bundle)
    }
    var notes: [String] = []
    if let names = titles(.removed, isCertain: true) {
        notes.append(text("Removed together with column \"\(column)\": \(names)."))
    }
    if let names = titles(.removed, isCertain: false) {
        notes.append(text("These may use column \"\(column)\" and are then removed with it: \(names)."))
    }
    let lost = Set(dependents.filter { $0.outcome == .removed }.map(\.kind))
    if lost.contains(.uniqueIndex) {
        notes.append(text("Without its unique index the table accepts duplicate values that it refuses now."))
    }
    if dependents.contains(where: { $0.outcome == .removed && $0.kind == .constraint && $0.losesRule }) {
        notes.append(text("Without its constraint the table accepts rows that it refuses now."))
    }
    if lost.contains(.generatedColumn) {
        notes.append(text("The values of a removed generated column are deleted too."))
    }
    let open = dependents.filter { $0.outcome == .unsettled }
    if !open.isEmpty {
        let names = dependentTitles(open, bundle: bundle)
        notes.append(text("The server may remove these with column \"\(column)\", or keep the column because of them: \(names)."))
    }
    let broken = dependents.filter { $0.outcome == .broken }
    if !broken.isEmpty {
        let names = dependentTitles(broken, bundle: bundle)
        notes.append(text("These may use column \"\(column)\", and then stop working or give another result once it is removed: \(names)."))
    }
    if let names = titles(.refused, isCertain: true) {
        notes.append(text("The server does not remove column \"\(column)\" as long as these use it: \(names)."))
    }
    if let names = titles(.refused, isCertain: false) {
        notes.append(text("These may use column \"\(column)\", and the server then refuses to remove it: \(names)."))
    }
    return notes
}

/// The titles in one line. A table can have hundreds of partitions with an
/// index each, so of those only the first are named, the ones that keep rows
/// out before the others.
private func dependentTitles(_ dependents: [ColumnDependent], bundle: Bundle) -> String {
    let own = dependents.filter { $0.table == nil }
    let others = dependents.filter { $0.table != nil }
    func isRule(_ dependent: ColumnDependent) -> Bool { dependent.kind == .uniqueIndex || dependent.kind == .constraint }
    let named = (others.filter(isRule) + others.filter { !isRule($0) }).prefix(5)
    var titles = (own + named).map { dependentTitle($0, bundle: bundle) }
    let rest = others.count - named.count
    if rest > 0 {
        titles.append(String(localized: "\(rest) more in partitions and child tables", bundle: bundle))
    }
    return titles.joined(separator: ", ")
}

private func dependentTitle(_ dependent: ColumnDependent, bundle: Bundle) -> String {
    let name = dependent.name
    // The server's own words for another object name its table.
    if let table = dependent.table, dependent.kind != .other {
        var alone = dependent
        alone.table = nil
        return "\(dependentTitle(alone, bundle: bundle)) (\(table))"
    }
    return switch dependent.kind {
    case .index: String(localized: "index \"\(name)\"", bundle: bundle)
    case .uniqueIndex: String(localized: "unique index \"\(name)\"", bundle: bundle)
    case .constraint: String(localized: "constraint \"\(name)\"", bundle: bundle)
    case .statistics: String(localized: "statistics \"\(name)\"", bundle: bundle)
    case .generatedColumn: String(localized: "generated column \"\(name)\"", bundle: bundle)
    case .other: name
    }
}

func unsavedGridMessage(_ table: String, bundle: Bundle = berryModuleBundle) -> String {
    String(
        localized: "The open tab of table \"\(table)\" has unsaved changes. Save or discard them before the table gets another name.",
        bundle: bundle
    )
}

/// Whether a column has another name or is gone after the statement. MySQL,
/// MariaDB and SQL Server then leave views, triggers and routines as they are
/// (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html,
/// https://mariadb.com/docs/server/reference/sql-statements/data-definition/alter/alter-table,
/// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
private func takesColumnName(_ statement: PlannedStatement) -> Bool {
    statement.changes.contains { change in
        switch change {
        case .dropColumn, .renameColumn: true
        case .alterColumn(_, let old, let new): old.name != new.name
        default: false
        }
    }
}

/// The warnings that do not hold back a schema change, each once however many
/// statements it applies to. What a removed column takes with it comes first.
/// `driver` is the engine they run on, for what only some of them do.
func alterationWarnings(
    for statements: [PlannedStatement], driver: DriverID? = nil, bundle: Bundle = berryModuleBundle
) -> [String] {
    let risks = statements.reduce(into: Set<ChangeRisk>()) { $0.formUnion($1.risks) }
    let uses = risks.compactMap { risk -> RemovedColumnUses? in
        if case .columnUsed(let found) = risk { found } else { nil }
    }
    // Several tables of one review can lose a column of the same name.
    var warnings = uses.sorted { ($0.table.name, $0.column) < ($1.table.name, $1.column) }.flatMap {
        removedColumnNotes($0, column: "\($0.table.name).\($0.column)", bundle: bundle)
    }
    // First, since it is the only one that says what to do before.
    if risks.contains(.tableCopied) {
        warnings.insert(String(
            localized: "SQLite can't make this change in the table itself. The table is made again under another name, its rows are copied, and the copy takes its place. All of it is one transaction: if a step fails or you stop it, the table is as it was. Make a backup first. If ANALYZE was run on the table, run it again afterwards.",
            bundle: bundle
        ), at: 0)
    }
    if driver == .mysql || driver == .sqlserver, statements.contains(where: takesColumnName) {
        warnings.append(String(
            localized: "Views, triggers and routines may use a column that is removed or gets another name. This server doesn't check them, so they fail the next time they run.",
            bundle: bundle
        ))
    }
    let converts = risks.contains { if case .valuesConverted = $0 { true } else { false } }
    if converts, driver == .sqlite {
        warnings.append(String(
            localized: "SQLite converts the values of a changed column where the new type prefers another kind, without an error. Text such as 0123 becomes the number 123, and text that is no number stays text. Very long numbers can lose their last digits.",
            bundle: bundle
        ))
    } else if converts {
        warnings.append(String(
            localized: "The server converts the values of a changed column and may lock the table while it does. Digits, times or text that the new type can't hold may be rounded or cut without an error.",
            bundle: bundle
        ))
    }
    let numbered = risks.compactMap { risk -> String? in if case .rowsNumbered(let column) = risk { column } else { nil } }
    for column in numbered.sorted() {
        warnings.append(String(
            localized: "Column \"\(column)\" becomes the number of each row (rowid), and the numbers the rows had are gone. A full-text index that takes its text from this table has to be built again.",
            bundle: bundle
        ))
    }
    if risks.contains(where: { if case .valuesReplaced = $0 { true } else { false } }) {
        warnings.append(String(
            localized: "Strict mode is off for this connection (sql_mode), so the server doesn't refuse a value that the changed column can't hold. It stores another one, such as 0, an empty text or the beginning of the text.",
            bundle: bundle
        ))
    }
    if risks.contains(.tableRewritten) {
        warnings.append(String(
            localized: "The server writes the whole table again for the new type of a column. Nobody else can read or change the table until that is done.",
            bundle: bundle
        ))
    }
    if risks.contains(where: { if case .sequenceKept = $0 { true } else { false } }) {
        warnings.append(String(
            localized: "The default of a widened column takes its numbers from a sequence, and the sequence keeps its own type. One that serial made still ends at the largest number of the old type, until ALTER SEQUENCE … AS bigint raises it.",
            bundle: bundle
        ))
    }
    if risks.contains(.tableRenamed) {
        warnings.append(String(
            localized: "Views, routines and applications may still use the old name of the table. They are not changed here.",
            bundle: bundle
        ))
        // MySQL and MariaDB keep them by the name of the table
        // (https://dev.mysql.com/doc/refman/8.4/en/rename-table.html,
        // https://mariadb.com/kb/en/rename-table/).
        if driver == .mysql {
            warnings.append(String(
                localized: "Rights that were granted on the table itself stay with its old name. Grant them again under the new name, or users lose access that they have now.",
                bundle: bundle
            ))
        }
    }
    if risks.contains(.foreignKeyGap) {
        warnings.append(String(
            localized: "The old foreign key is removed before the new one is added. If the server refuses the new one, the old one stays removed, and a tab then holds the statement that brings it back.",
            bundle: bundle
        ))
    }
    if risks.contains(.indexRebuild) {
        warnings.append(String(
            localized: "A changed index is dropped and built again from the columns and uniqueness shown here.",
            bundle: bundle
        ))
    }
    if risks.contains(.nonTransactional) {
        warnings.append(String(
            localized: "This database can't undo these statements together. If one fails, the ones before it stay applied.",
            bundle: bundle
        ))
    }
    // Two removed columns can mean the same for the table.
    var said: Set<String> = []
    return warnings.filter { said.insert($0).inserted }
}
