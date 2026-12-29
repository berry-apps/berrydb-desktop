import BerryDriverKit
import Foundation

/// The changes an edit asks for, in the order they run, and the edits that
/// cannot be expressed as one. A plan with a blocked edit must not be
/// applied: running the rest would leave the table different from the design
/// on screen.
public struct SchemaChangePlan: Sendable, Equatable {
    public var changes: [SchemaChange]
    public var blocked: [BlockedEdit]
    /// The indexes that `changes` drops and creates again with another
    /// definition, by the name they had.
    public var rebuiltIndexes: Set<String>
    /// The columns whose values the server converts, by the name they get. A
    /// change known to keep every value is not among them.
    public var convertedColumns: Set<String>
    /// What removing a column does to other objects, which its statement does
    /// not say.
    public var columnUses: [RemovedColumnUses]

    public init(
        changes: [SchemaChange] = [], blocked: [BlockedEdit] = [], rebuiltIndexes: Set<String> = [],
        convertedColumns: Set<String> = [], columnUses: [RemovedColumnUses] = []
    ) {
        self.changes = changes
        self.blocked = blocked
        self.rebuiltIndexes = rebuiltIndexes
        self.convertedColumns = convertedColumns
        self.columnUses = columnUses
    }

    /// The risks of one change of this plan by itself.
    func risks(of change: SchemaChange) -> Set<ChangeRisk> {
        switch change {
        case .dropColumn(let table, let column):
            Set(columnUses.filter { $0.table == table && $0.column == column.name }.map { ChangeRisk.columnUsed($0) })
                .union([.dataLoss(column: column.name)])
        case .alterColumn(_, let old, let column) where convertedColumns.contains(column.name):
            old.definition?.replacesValues == true
                ? [.valuesConverted(column: column.name), .valuesReplaced(column: column.name)]
                : [.valuesConverted(column: column.name)]
        case .alterColumn(_, let old, let new) where ColumnTypeRules.isWiderInteger(new.type, than: old.type):
            new.defaultValue?.contains("nextval(") == true
                ? [.tableRewritten, .sequenceKept(column: new.name)]
                : [.tableRewritten]
        case .renameTable: [.tableRenamed]
        case .dropTable(_, let table): Set(table.columns.map { .dataLoss(column: $0.name) })
        case .dropIndex(_, let index) where rebuiltIndexes.contains(index.name): [.indexRebuild]
        case .dropKey(_, let key) where rebuiltIndexes.contains(key.name ?? ""): [.indexRebuild]
        default: []
        }
    }
}

/// The objects that use a column which a plan removes, by the names they have
/// before it. Those that the plan itself removes or refuses are not among
/// them.
public struct RemovedColumnUses: Sendable, Hashable {
    public let table: TableRef
    public let column: String
    /// Each with its `outcome`. Nil when the server did not say what uses the
    /// column.
    public var dependents: [ColumnDependent]?

    public init(table: TableRef, column: String, dependents: [ColumnDependent]?) {
        self.table = table
        self.column = column
        self.dependents = dependents
    }
}

/// An edit of a table's design that cannot be applied. It names the
/// element and the reason as values, because the text shown for it is
/// translated in the UI.
public struct BlockedEdit: Sendable, Equatable, Identifiable {
    /// The element of the design, by the id it keeps while it is edited.
    public enum Subject: Sendable, Hashable {
        case table
        case column(UUID)
        case index(UUID)
        case foreignKey(UUID)
        case primaryKey
        case check(UUID)
    }

    public enum Reason: Sendable, Hashable {
        /// The engine has no statements for changing a table.
        case unsupportedEngine
        /// The table's name or schema differs.
        case tableMoved
        /// It is not shown that the engine keeps the keys and views that use
        /// the table.
        case tableRenamed
        /// A name or another required field is empty.
        case incomplete
        /// The engine changes a column only by building its table again.
        case typeChanged
        case nullabilityChanged
        case defaultChanged
        case typeMissing
        case columnIsGenerated
        /// The definition the statement has to repeat was not read.
        case columnUnreadable
        /// The column has an attribute, or the session a setting, with which
        /// the statement would change more than was asked for.
        case columnHas(String)
        /// Its own check names the column by the name it is losing.
        case checkNamesColumn
        /// The server does not remove the column while it has this, and no
        /// statement here takes it off.
        case columnKept(by: String)
        case primaryKeyChanged
        /// Columns or indexes that take each other's names, listed by the
        /// names they had.
        case renameCycle([String])
        /// The index would lose this, which the designer does not write.
        /// Empty when its definition was not read whole.
        case indexHas([String])
        /// The engine cannot rename an index.
        case indexRenamed
        /// The index or foreign key uses a column that the edit removes.
        case usesRemovedColumn(String)
        /// The key refers to a table that the same edit removes.
        case referencesDroppedTable(String)
        /// The engine cannot add a foreign key to an existing table.
        case foreignKeyAdded
        /// The engine changes a key only by building its table again.
        case foreignKeyChanged
        case foreignKeyRemoved
        /// The name, the target or a rule of the key was not read.
        case foreignKeyUnread
        /// The key has something that no statement of this app gives back.
        case foreignKeyHas(String)
        /// The primary key, or the keys that refer to it, were not read.
        case keyUnread
        /// The primary key would lose this when it is made again.
        case keyHas([String])
        /// Foreign keys of these tables need the key or the index.
        case keyReferenced(by: [String])
        /// This column is AUTO_INCREMENT and no index would begin with it.
        case numbersRows(String)
        /// The index belongs to an exclusion constraint.
        case exclusionConstraint
        /// The server has the check and did not give its text.
        case checkUnread
        /// The check is a part of its column.
        case checkOfColumn
        /// The check would lose this when it is made again.
        case checkHas([String])
        /// The engine makes the change with a copy of the table, and a
        /// virtual table cannot be copied.
        case tableIsVirtual
        /// The copy could lose a part of the table that was not understood.
        case tableUnreadable
        /// This connection has a temporary object that belongs to the table
        /// or hides it.
        case temporaryObject
        /// SQLite numbers new rows with this column as long as it is what it
        /// is.
        case numbersItself(String)
        /// The key uses a column that the same edit adds.
        case usesNewColumn(String)
        /// The key refers to a table or a column that takes a name another
        /// one has until then.
        case usesTakenName(String)
        /// The same plan copies another table of the SQLite file, during which
        /// nothing checks the rows that refer to this one.
        case removedBesideCopy
    }

    public let subject: Subject
    /// What the element is called on screen; empty for one without a name.
    public let name: String
    public let reason: Reason

    public init(subject: Subject, name: String, reason: Reason) {
        self.subject = subject
        self.name = name
        self.reason = reason
    }

    public var id: Self { self }
}

extension BlockedEdit: Hashable {}

extension BlockedEdit {
    /// The `sql_mode` that stands in the way, where it is one that hides a
    /// part of the definition or gives it another meaning.
    public var sqlMode: String? {
        let named: String? = switch reason {
        case .columnHas(let attribute): attribute
        case .checkHas(let properties): properties.first
        default: nil
        }
        guard let named, named.hasPrefix("sql_mode = ") else { return nil }
        return String(named.dropFirst("sql_mode = ".count))
    }
}

// MARK: - Undoing one blocked edit

extension BlockedEdit {
    /// `edited` with this edit taken back to what `original` holds and every
    /// other edit kept.
    public func reverted(in edited: TableDesign, original: TableDesign) -> TableDesign {
        var design = edited
        switch (subject, reason) {
        case (_, .unsupportedEngine), (.table, .tableUnreadable):
            design = original
        case (.table, _):
            design.name = original.name
            design.database = original.database
        case (.column(let id), .columnKept):
            Self.restore(id, in: &design.columns, from: original.columns)
        case (.column, .renameCycle(let names)):
            for column in original.columns where names.contains(column.name) {
                Self.update(column.id, in: &design.columns) { $0.name = column.name }
            }
        case (.index, .renameCycle(let names)):
            for index in original.indexes where names.contains(index.name) {
                Self.update(index.id, in: &design.indexes) { $0.name = index.name }
            }
        case (.foreignKey(let id), .referencesDroppedTable):
            // The removed table is not part of this design, so the key goes.
            design.foreignKeys.removeAll { $0.id == id }
        case (_, .usesRemovedColumn(let name)):
            // A foreign key can also use a column that another table loses.
            let column = original.columns.first { $0.name == name }
            if let column, !edited.columns.contains(where: { $0.id == column.id }) {
                Self.restore(column.id, in: &design.columns, from: original.columns)
            } else if case .foreignKey(let id) = subject {
                Self.restore(id, in: &design.foreignKeys, from: original.foreignKeys)
            }
        case (.column(let id), _):
            revertColumn(id, in: &design, original: original)
        case (.index(let id), _):
            Self.restore(id, in: &design.indexes, from: original.indexes)
        case (.foreignKey(let id), _):
            Self.restore(id, in: &design.foreignKeys, from: original.foreignKeys)
        case (.primaryKey, _):
            for column in original.columns where column.isPrimaryKey && !design.columns.contains(where: { $0.id == column.id }) {
                Self.restore(column.id, in: &design.columns, from: original.columns)
            }
            let keyColumns = Set(original.columns.filter(\.isPrimaryKey).map(\.id))
            for place in design.columns.indices { design.columns[place].isPrimaryKey = keyColumns.contains(design.columns[place].id) }
            design.keys = original.keys
        case (.check(let id), _):
            var checks = design.checks ?? []
            Self.restore(id, in: &checks, from: original.checks ?? [])
            design.checks = checks
        }
        return design
    }

    private func revertColumn(_ id: UUID, in design: inout TableDesign, original: TableDesign) {
        guard let before = original.columns.first(where: { $0.id == id }) else {
            let isAboutTheKey = switch reason {
            case .primaryKeyChanged, .keyUnread, .usesNewColumn: true
            default: false
            }
            if isAboutTheKey {
                Self.update(id, in: &design.columns) { $0.isPrimaryKey = false }
            } else {
                design.columns.removeAll { $0.id == id }
            }
            return
        }
        Self.update(id, in: &design.columns) { column in
            switch reason {
            case .typeChanged: column.type = before.type
            case .nullabilityChanged: column.isNullable = before.isNullable
            case .defaultChanged: column.defaultValue = before.defaultValue
            case .primaryKeyChanged, .keyUnread: column.isPrimaryKey = before.isPrimaryKey
            case .tableIsVirtual, .tableUnreadable, .temporaryObject:
                column.isPrimaryKey = before.isPrimaryKey
                column.type = before.type
                column.isNullable = before.isNullable
                column.defaultValue = before.defaultValue
            case .typeMissing, .columnIsGenerated, .columnUnreadable, .columnHas, .checkNamesColumn, .numbersItself:
                // A column of the primary key takes no NULL, which is then
                // the change that was blocked.
                if before.isNullable, !before.isPrimaryKey { column.isPrimaryKey = false }
                column.type = before.type
                column.isNullable = before.isNullable
                column.defaultValue = before.defaultValue
            default: column.name = before.name
            }
        }
    }

    static func update<Element: Identifiable>(
        _ id: Element.ID, in elements: inout [Element], _ change: (inout Element) -> Void
    ) {
        guard let index = elements.firstIndex(where: { $0.id == id }) else { return }
        change(&elements[index])
    }

    /// Puts the original element back, or removes the element when the
    /// original has none with this id.
    static func restore<Element: Identifiable>(
        _ id: Element.ID, in elements: inout [Element], from original: [Element]
    ) {
        guard let position = original.firstIndex(where: { $0.id == id }) else {
            elements.removeAll { $0.id == id }
            return
        }
        if let index = elements.firstIndex(where: { $0.id == id }) {
            elements[index] = original[position]
        } else {
            elements.insert(original[position], at: min(position, elements.count))
        }
    }
}

// MARK: - Refusals

/// The design holds edits that cannot be applied, so nothing was sent.
public struct BlockedEditsError: LocalizedError, Sendable {
    public let edits: [BlockedEdit]

    public var errorDescription: String? {
        "The design has \(edits.count) edits that can't be applied, so nothing was changed."
    }
}

/// The server does not check whether these views and triggers still work
/// after the change, so nothing was sent.
public struct UncheckedObjectsError: LocalizedError, Sendable, Equatable {
    /// In the words of the catalog, such as `view v`.
    public let objects: [String]

    public init(objects: [String]) { self.objects = objects }

    public var errorDescription: String? {
        "The server does not check whether these still work after a column is removed or renamed, so nothing was applied: "
            + objects.joined(separator: ", ")
    }
}

/// The table no longer matches what the edits were made from, so nothing was
/// sent for it. Inside a `PartialApplyError` the statements before stay.
public struct TableChangedError: LocalizedError, Sendable {
    public let table: TableRef

    public var errorDescription: String? {
        "The table \"\(table.name)\" was changed in the database in the meantime, so what was planned for it was not run."
    }
}
