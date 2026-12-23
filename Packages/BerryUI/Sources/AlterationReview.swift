import BerryCore
import Foundation

/// What holds back Apply in the table designer.
struct AlterationReview: Equatable {
    /// Edits that cannot be applied. Applying the rest would leave a table
    /// that differs from the one on screen.
    var blocked: [BlockedEdit] = []
    /// Columns whose values are deleted, by the name they have in the table.
    var droppedColumns: [String] = []

    /// Whether Apply may run once the columns in `acknowledged` are ticked.
    func allowsApply(acknowledging acknowledged: Set<String>) -> Bool {
        blocked.isEmpty && acknowledged.isSuperset(of: droppedColumns)
    }
}

extension AlterationReview {
    init(plan: SchemaChangePlan) {
        self.init(
            blocked: plan.blocked,
            droppedColumns: plan.changes.compactMap { change in
                if case .dropColumn(_, let column) = change { column.name } else { nil }
            }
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
        return text("Renaming a table or moving it to another schema isn't supported here.")
    case .incomplete:
        return switch edit.subject {
        case .table, .column: text("A column has no name. Fill it in or remove the row.")
        case .index: text("An index needs a name and at least one column. Fill them in or remove the row.")
        case .foreignKey: text("A foreign key needs a column, a referenced table and a referenced column. Fill them in or remove the row.")
        }
    case .typeChanged:
        return text("Changing the type of column \"\(name)\" isn't supported yet.")
    case .nullabilityChanged:
        return text("Changing whether column \"\(name)\" allows NULL isn't supported yet.")
    case .defaultChanged:
        return text("Changing the default of column \"\(name)\" isn't supported yet.")
    case .primaryKeyChanged:
        return text("Changing the primary key (\"\(name)\") isn't supported yet.")
    case .renameCycle(let names):
        let list = names.joined(separator: ", ")
        return text("These take each other's names, which can't be done in one step here: \(list). Rename one of them to a free name first.")
    case .indexRenamed:
        return text("This database can't rename index \"\(name)\". Remove it and add an index with the new name.")
    case .usesRemovedColumn(let column):
        return switch edit.subject {
        case .foreignKey: text("The foreign key on \"\(name)\" uses column \"\(column)\", which is being removed.")
        case .table, .column, .index: text("Index \"\(name)\" uses column \"\(column)\", which is being removed. Remove or change the index too.")
        }
    case .foreignKeyAdded:
        return text("This database can't add a foreign key to an existing table.")
    case .foreignKeyChanged:
        return text("Changing the foreign key on \"\(name)\" isn't supported yet.")
    case .foreignKeyRemoved:
        return text("Removing the foreign key on \"\(name)\" isn't supported yet.")
    }
}

/// The warnings that do not hold back a schema change, each once however many
/// statements it applies to.
func alterationWarnings(for statements: [PlannedStatement], bundle: Bundle = berryModuleBundle) -> [String] {
    let risks = statements.reduce(into: Set<ChangeRisk>()) { $0.formUnion($1.risks) }
    var warnings: [String] = []
    if risks.contains(.indexRebuild) {
        warnings.append(String(
            localized: "A changed index is dropped and built again from the columns and uniqueness shown here. Anything else it has, such as a filter, a sort order or an expression, is lost.",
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
