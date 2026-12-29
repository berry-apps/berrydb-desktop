import BerryDriverKit

/// A table of a SQLite file made again with another definition, which is how
/// SQLite changes a type, a default or a key
/// (https://www.sqlite.org/lang_altertable.html#otheralter). A copy of the
/// table takes its place, so the change holds everything that would be lost
/// with the old one.
public struct TableRebuild: Sendable, Hashable {
    /// The table before.
    let source: SQLiteTableSource
    /// Its CREATE TABLE statement after the change, under its own name.
    let sql: String
    /// What becomes different, by the names before the plan.
    public let changes: [SchemaChange]

    var inverse: TableRebuild {
        var after = source
        after.sql = sql
        return TableRebuild(source: after, sql: source.sql, changes: changes.reversed().map(\.inverse))
    }

    /// The columns whose values SQLite converts, by the names before the
    /// plan.
    var convertedColumns: [String] {
        let isStrict = SQLiteTableText(sql)?.isStrict ?? true
        return changes.compactMap { change in
            guard case .alterColumn(_, let old, let new) = change else { return nil }
            return ColumnAffinity.converts(from: old.type, to: new.type, isStrict: isStrict) ? new.name : nil
        }
    }

    /// The column that becomes the number of the row and was not before.
    /// SQLite puts the next number in place of a NULL there, also when the
    /// column says NOT NULL (verified against SQLite 3.54.0,
    /// https://www.sqlite.org/lang_createtable.html#rowid).
    var newRowNumber: String? {
        guard let after = SQLiteTableText(sql)?.numberingColumn, after != SQLiteTableText(source.sql)?.numberingColumn else { return nil }
        return after
    }

    /// The columns of the new key that get another type, with what they
    /// prefer then.
    var convertedKeyColumns: [(name: String, affinity: ColumnAffinity)] {
        guard let after = SQLiteTableText(sql), let key = after.primaryKey else { return [] }
        return changes.compactMap { change in
            guard case .alterColumn(_, let old, let new) = change, key.columns.contains(new.name), old.type != new.type else { return nil }
            // In a STRICT table ANY converts nothing
            // (https://www.sqlite.org/stricttables.html).
            if after.isStrict, new.type.uppercased() == "ANY" { return nil }
            return (new.name, ColumnAffinity(new.type))
        }
    }

    /// The tables whose foreign keys the change could break: its own and
    /// those that refer to it.
    func checkedTables(beside table: TableRef) -> [String] {
        [table.name] + Set(source.references.map(\.table)).sorted()
    }
}

/// Which values a column prefers, by the name of its type
/// (https://www.sqlite.org/datatype3.html#determination_of_column_affinity).
package enum ColumnAffinity {
    case number, real, text, blob

    package init(_ type: String) {
        let type = type.uppercased()
        func has(_ words: String...) -> Bool { words.contains { type.contains($0) } }
        // INTEGER and NUMERIC store the same values
        // (https://www.sqlite.org/datatype3.html#type_affinity).
        if has("INT") {
            self = .number
        } else if has("CHAR", "CLOB", "TEXT") {
            self = .text
        } else if type.isBlank || has("BLOB") {
            self = .blob
        } else {
            self = has("REAL", "FLOA", "DOUB") ? .real : .number
        }
    }

    /// Whether a stored value can become another one. A column without a
    /// preference takes each value as it is.
    static func converts(from old: String, to new: String, isStrict: Bool) -> Bool {
        guard old != new else { return false }
        let after = ColumnAffinity(new)
        return isStrict || (after != .blob && after != ColumnAffinity(old))
    }
}

// MARK: - The statements

extension TableRebuild {
    /// The one that copies the rows. OR ABORT, since a constraint with its own
    /// ON CONFLICT clause would leave a row out or put a default in its place
    /// without an error (https://www.sqlite.org/lang_conflict.html).
    static let copies = "INSERT OR ABORT INTO "
    private static let replaces = "DROP TABLE "

    /// Off, DROP TABLE leaves the rows of other tables alone, which it
    /// otherwise deletes or changes as if every row had been deleted
    /// (https://www.sqlite.org/foreignkeys.html#fk_schemacommands).
    static let leavesReferences = "PRAGMA foreign_keys = OFF"
    /// On, giving the copy the name of the table changes nothing in the
    /// views, triggers and keys that use the name. Off, SQLite reads all of
    /// them at that moment and refuses, because the table a view selects from
    /// is not there (verified against SQLite 3.54.0).
    static let leavesNames = "PRAGMA legacy_alter_table = ON"

    static let keyCheck = "PRAGMA foreign_key_check"

    static func checksKeys(of table: String, dialect: any SQLDialect) -> String {
        "\(keyCheck)(\(dialect.quoteIdentifier(table)))"
    }

    /// The order SQLite describes, without the settings before it and the
    /// check of the keys after it. Nil when the text of the table cannot be
    /// written under another name.
    func statements(for table: TableRef, dialect: any SQLDialect) -> [PlannedStatement]? {
        guard let before = SQLiteTableText(source.sql), let after = SQLiteTableText(sql),
              let create = after.sql(named: source.temporaryName) else { return nil }
        let old = dialect.quoteIdentifier(table.name)
        let new = dialect.quoteIdentifier(source.temporaryName)
        let columns = source.writtenColumns.map(dialect.quoteIdentifier)
        // A row keeps its number, which a full-text index can refer to it by.
        // A column that is the number brings it along.
        let number = after.numberingColumn == nil ? after.rowidName : nil
        let into = (([number].compactMap { $0 }) + columns).joined(separator: ", ")

        var sqls = [create, "\(Self.copies)\(new) (\(into)) SELECT \(into) FROM \(old)"]
        if after.primaryKey?.isAutoincrement == true, before.primaryKey?.isAutoincrement == true {
            // The highest number there was, which can be that of a deleted
            // row (https://www.sqlite.org/autoinc.html).
            let copy = dialect.stringLiteral(source.temporaryName)
            sqls.append("DELETE FROM sqlite_sequence WHERE name = \(copy)")
            sqls.append(
                "INSERT INTO sqlite_sequence (name, seq) SELECT \(copy), seq FROM sqlite_sequence WHERE name = \(dialect.stringLiteral(table.name))"
            )
        }
        sqls.append(Self.replaces + old)
        sqls.append("ALTER TABLE \(new) RENAME TO \(old)")
        sqls += source.followers
        return sqls.map { sql in
            PlannedStatement(sql: sql, risks: risks(of: sql), changes: [.rebuildTable(table, self)])
        }
    }

    private func risks(of sql: String) -> Set<ChangeRisk> {
        if sql.hasPrefix(Self.replaces) { return [.tableCopied] }
        guard sql.hasPrefix(Self.copies) else { return [] }
        var risks = Set(convertedColumns.map { ChangeRisk.valuesConverted(column: $0) })
        if let newRowNumber { risks.insert(.rowsNumbered(column: newRowNumber)) }
        return risks
    }
}

// MARK: - Finding what becomes different

extension SQLiteTableSource.Obstacle {
    var reason: BlockedEdit.Reason {
        switch self {
        case .virtualTable: .tableIsVirtual
        case .unreadable: .tableUnreadable
        case .temporaryObject: .temporaryObject
        }
    }
}

/// Collects the edits of one table that SQLite has no statement for, and
/// writes them into the text of the table.
///
/// The table is made again before anything else runs, so everything here goes
/// by the names from before the edit. The statements that rename a table or a
/// column then change these texts too
/// (https://www.sqlite.org/lang_altertable.html#altertabrename).
struct SQLiteRebuild {
    struct ColumnEdit {
        let subject: BlockedEdit.Subject
        /// Both by the name the column has now.
        let old: ColumnSpec
        let new: ColumnSpec
        let finalName: String
    }

    private let original: TableDesign
    private let source: SQLiteTableSource
    private let table: TableRef
    private var text: SQLiteTableText
    private var changes: [SchemaChange] = []
    private(set) var blocked: [BlockedEdit] = []
    /// By the names the columns get.
    private(set) var converted: Set<String> = []
    var columns: [ColumnEdit] = []

    /// Nil for a table that cannot be copied.
    init?(_ original: TableDesign) {
        guard let source = original.rebuildSource, source.obstacle == nil, let text = SQLiteTableText(source.sql) else { return nil }
        self.original = original
        self.source = source
        self.text = text
        table = original.plainRef
    }

    private mutating func block(_ subject: BlockedEdit.Subject, _ name: String, _ reason: BlockedEdit.Reason) {
        blocked.append(BlockedEdit(subject: subject, name: name, reason: reason))
    }

    // MARK: Keys

    /// Before the columns are changed, which are part of the new key.
    mutating func changePrimaryKey(to edited: TableDesign) {
        let before = original.columns.filter(\.isPrimaryKey)
        // A new column in the key is blocked by itself.
        let wanted = Set(edited.columns.filter(\.isPrimaryKey).map(\.id))
        let after = original.columns.filter { wanted.contains($0.id) }
        guard before.map(\.id) != after.map(\.id) else { return }
        let old = text.primaryKey
        let name = old?.name ?? "PRIMARY KEY"
        let count = blocked.count
        if let old {
            let tables = Set(source.references.filter { $0.columns == Set(old.columns) }.map(\.table))
            if !tables.isEmpty { block(.primaryKey, name, .keyReferenced(by: tables.sorted())) }
            if old.isAutoincrement { block(.primaryKey, name, .numbersItself(old.columns[0])) }
            if !after.isEmpty, !old.extras.isEmpty { block(.primaryKey, name, .keyHas(old.extras)) }
        }
        // Such a table is kept in the order of its key and needs one
        // (https://www.sqlite.org/withoutrowid.html).
        if after.isEmpty, !text.hasRowid { block(.primaryKey, name, .keyHas(["WITHOUT ROWID"])) }
        guard blocked.count == count else { return }

        if let old {
            text.removePrimaryKey()
            changes.append(.dropKey(table, KeySpec(name: old.name, columns: old.columns, isPrimary: true)))
        }
        guard !after.isEmpty else { return }
        // The columns that stay keep their order.
        let kept = (old?.columns ?? []).filter { name in after.contains { $0.name == name } }
        let columns = kept + after.map(\.name).filter { !kept.contains($0) }
        text.addPrimaryKey(columns, name: old?.name)
        changes.append(.addKey(table, KeySpec(name: old?.name, columns: columns, isPrimary: true)))
    }

    mutating func removeForeignKey(_ key: ForeignKeyDesign) {
        guard let found = written(key) else { return block(.foreignKey(key.id), key.title, .tableUnreadable) }
        text.remove(found)
        changes.append(.dropForeignKey(table, spec(of: key, writtenAs: found)))
    }

    /// - Parameter spec: by the names the table and its columns have now.
    mutating func addForeignKey(_ spec: ForeignKeySpec, for key: ForeignKeyDesign, replacing old: ForeignKeyDesign?) {
        var spec = spec
        if let old {
            guard let found = written(old) else { return block(.foreignKey(key.id), old.title, .tableUnreadable) }
            text.remove(found)
            changes.append(.dropForeignKey(table, self.spec(of: old, writtenAs: found)))
            spec.constraintName = found.name
            spec.attributes = found.extras
        }
        text.add(foreignKey(spec, of: table, dialect: SQLiteDialect(), leavingOutOwnSchema: true))
        changes.append(.addForeignKey(table, spec))
    }

    private func spec(of key: ForeignKeyDesign, writtenAs found: SQLiteTableText.ForeignKey) -> ForeignKeySpec {
        var spec = ForeignKeySpec(key)
        spec.constraintName = found.name
        spec.attributes = found.extras
        return spec
    }

    /// The key in the text, nil when it is not there or there twice.
    private func written(_ key: ForeignKeyDesign) -> SQLiteTableText.ForeignKey? {
        let columns = key.pairs.map(\.column)
        let parents = key.pairs.map { $0.referencedColumn.lowercased() }
        let found = text.foreignKeys.filter { other in
            guard other.columns == columns, other.table.lowercased() == key.referencedTable.lowercased() else { return false }
            return other.parentColumns.map { $0.map { $0.lowercased() } == parents } ?? true
        }
        return found.count == 1 ? found[0] : nil
    }

    // MARK: Columns

    private mutating func change(_ edit: ColumnEdit) {
        let name = edit.old.name
        if edit.old.type != edit.new.type {
            let type = edit.new.type
            guard SQLiteTableText.isType(type) else { return block(edit.subject, name, .columnHas(type)) }
            if text.numberingColumn == name, type.uppercased() != "INTEGER" { return block(edit.subject, name, .numbersItself(name)) }
            text.setType(type, of: name)
            if ColumnAffinity.converts(from: edit.old.type, to: type, isStrict: text.isStrict) { converted.insert(edit.finalName) }
        }
        if edit.old.isNullable != edit.new.isNullable { text.setNullable(edit.new.isNullable, of: name) }
        if edit.old.defaultValue != edit.new.defaultValue {
            var value: String?
            if let typed = edit.new.defaultValue {
                value = SQLiteTableText.defaultText(typed)
                if value == nil { return block(edit.subject, name, .columnHas("DEFAULT \(typed)")) }
            }
            text.setDefault(value, of: name)
        }
        changes.append(.alterColumn(table, from: edit.old, to: edit.new))
    }

    /// SQLite 3.53 changes the NULL rule of a column where it is, so a table
    /// with no other edit is not copied.
    private var isDirect: Bool {
        source.changesNullRule && changes.isEmpty && columns.allSatisfy { edit in
            edit.old.type == edit.new.type && edit.old.defaultValue == edit.new.defaultValue
        }
    }

    /// What the edits become: the table made again, or its columns changed
    /// under the names they have after the renames.
    mutating func finish(renamed: TableRef) -> (rebuilt: [SchemaChange], altered: [SchemaChange]) {
        guard blocked.isEmpty else { return ([], []) }
        if isDirect {
            let altered: [SchemaChange] = columns.map { edit -> SchemaChange in
                var old = edit.old
                var new = edit.new
                old.name = edit.finalName
                new.name = edit.finalName
                return .alterColumn(renamed, from: old, to: new)
            }
            return ([], altered)
        }
        for edit in columns { change(edit) }
        guard blocked.isEmpty, !changes.isEmpty else { return ([], []) }
        guard let sql = text.sql() else {
            block(.table, original.name, .tableUnreadable)
            return ([], [])
        }
        return ([.rebuildTable(table, TableRebuild(source: source, sql: sql, changes: changes))], [])
    }
}
