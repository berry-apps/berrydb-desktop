import BerryCore
import Foundation

/// What holds back Apply in the table designer.
struct AlterationReview: Equatable {
    /// Edits that cannot be applied. Applying the rest would leave a table
    /// that differs from the one on screen.
    var blocked: [BlockedEdit] = []
    /// Columns whose values are deleted, by the name they have in the table.
    var droppedColumns: [String] = []
    /// Columns whose values are converted, by the name they get.
    var convertedColumns: [String] = []
    /// The table gets another name while its open grid holds edits, which are
    /// written for the old one.
    var unsavedGrid: String?

    /// Whether Apply may run once the columns in `acknowledged` and in
    /// `conversions` are ticked.
    func allowsApply(acknowledging acknowledged: Set<String>, conversions: Set<String> = []) -> Bool {
        blocked.isEmpty && unsavedGrid == nil && acknowledged.isSuperset(of: droppedColumns) && conversions.isSuperset(of: convertedColumns)
    }
}

extension AlterationReview {
    init(plan: SchemaChangePlan) {
        self.init(
            blocked: plan.blocked,
            droppedColumns: plan.changes.compactMap { change in
                if case .dropColumn(_, let column) = change { column.name } else { nil }
            },
            convertedColumns: plan.convertedColumns.sorted()
        )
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
    case .columnHas(let attribute):
        return text("Column \"\(name)\" can't be changed here without changing more than its definition: \(attribute).")
    case .checkNamesColumn:
        return text("A check of column \"\(name)\" uses its name. Apply the new name first, then the other changes.")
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
        case .check: text("The check \"\(name)\" uses column \"\(column)\", which is being removed. Remove or change the check too.")
        case .table, .column, .index, .primaryKey: text("Index \"\(name)\" uses column \"\(column)\", which is being removed. Remove or change the index too.")
        }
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
    case .checkHas(let properties):
        let list = properties.joined(separator: ", ")
        return text("The check \"\(name)\" can't be made again here as it is: \(list). It can be removed.")
    }
}

func unsavedGridMessage(_ table: String, bundle: Bundle = berryModuleBundle) -> String {
    String(
        localized: "The open tab of table \"\(table)\" has unsaved changes. Save or discard them before the table gets another name.",
        bundle: bundle
    )
}

/// The warnings that do not hold back a schema change, each once however many
/// statements it applies to.
func alterationWarnings(for statements: [PlannedStatement], bundle: Bundle = berryModuleBundle) -> [String] {
    let risks = statements.reduce(into: Set<ChangeRisk>()) { $0.formUnion($1.risks) }
    var warnings: [String] = []
    if risks.contains(where: { if case .valuesConverted = $0 { true } else { false } }) {
        warnings.append(String(
            localized: "The server converts the values of a changed column and may lock the table while it does. A value that doesn't fit is refused, or on some servers cut or replaced.",
            bundle: bundle
        ))
    }
    if risks.contains(.tableRewritten) {
        warnings.append(String(
            localized: "The server writes the whole table again for the new type of a column. Nobody else can read or change the table until that is done.",
            bundle: bundle
        ))
    }
    if risks.contains(.tableRenamed) {
        warnings.append(String(
            localized: "Views, routines and applications may still use the old name of the table. They are not changed here.",
            bundle: bundle
        ))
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
    return warnings
}
