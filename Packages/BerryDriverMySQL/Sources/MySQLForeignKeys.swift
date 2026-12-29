import BerryDriverKit

/// Finds the foreign keys that MySQL gives without all of their columns.
///
/// KEY_COLUMN_USAGE and COLUMNS have only the columns that the account may
/// read, and STATISTICS has every column of an index for an account with any
/// right to the table (`CAN_ACCESS_COLUMN` and `CAN_ACCESS_TABLE` in
/// `sql/dd/impl/system_views` of 8.4). InnoDB keeps an index that begins with
/// the columns of a key
/// (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html),
/// so a column of a key that is not listed stands in an index beside those
/// that are.
struct MySQLHiddenColumns {
    /// Both by `TableRef.spelledOut`, the columns by `String.spelledOut`.
    private var listed: [String: Set<String>] = [:]
    private var indexes: [String: [Set<String>]] = [:]

    mutating func list(_ column: String, of table: String) { listed[table, default: []].insert(column.spelledOut) }

    /// `columns` without the parts that are expressions.
    mutating func addIndex(_ columns: [String], of table: String) {
        indexes[table, default: []].append(Set(columns.map(\.spelledOut)))
    }

    /// The tables with an index over a column that is not listed.
    var tables: Set<String> { Set(indexes.keys.filter { !cutIndexes(of: $0).isEmpty }) }

    /// Whether a key of `table`, listed with `columns`, can have another one.
    /// A whole key looks the same when its index goes on with a column that
    /// is not listed.
    func canCut(_ columns: [String], of table: String) -> Bool {
        let columns = Set(columns.map(\.spelledOut))
        return cutIndexes(of: table).contains { $0.isSuperset(of: columns) }
    }

    private func cutIndexes(of table: String) -> [Set<String>] {
        let listed = listed[table] ?? []
        return (indexes[table] ?? []).filter { !$0.isSubset(of: listed) }
    }
}

/// Foreign keys put together from the rows of `KEY_COLUMN_USAGE`, one per
/// column, and of `REFERENTIAL_CONSTRAINTS`, one per key.
///
/// `isValidated` stays unknown: with `foreign_key_checks` off both servers
/// take rows without a parent and add a key without looking at the rows,
/// turning it on again checks none of them, and neither keeps a record
/// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_foreign_key_checks).
struct MySQLForeignKeys {
    /// A name as its bytes: `String` takes two Unicode forms of a name for
    /// one.
    private typealias Name = [UInt8]

    private struct Key {
        let source: TableRef
        var target: TableRef
        let name: String
        var pairs: [ForeignKeyConstraint.Pair] = []
        var isWhole = true
        var onDelete: ForeignKeyAction?
        var onUpdate: ForeignKeyAction?
    }

    private var keys: [Key] = []
    /// The server's `lower_case_table_names`.
    private let nameCase: Int64

    /// `columns`: schema, table, key, column, referenced schema, table and
    /// column, and `lower_case_table_names`, a key's columns in its order.
    ///
    /// A key's rows need not follow each other: MariaDB sorts the tables `p`
    /// and `P` as equal. An account that was granted single columns gets only
    /// their rows from MySQL, and the key then has only those pairs, see
    /// `markCut`.
    init(columns rows: [[BerryValue]]) {
        nameCase = rows.first?.integer(7) ?? 0
        var places: [[Name]: Int] = [:]
        for row in rows {
            guard let schema = row.text(0), let table = row.text(1), let name = row.text(2), let column = row.text(3),
                  let parentSchema = row.text(4), let parent = row.text(5) else { continue }
            let id = [schema, table, name].map { Name($0.utf8) }
            if places[id] == nil {
                places[id] = keys.count
                keys.append(Key(
                    source: TableRef(database: schema, name: table),
                    target: TableRef(database: parentSchema, name: parent), name: name
                ))
            }
            if let place = places[id] { keys[place].pairs.append(.init(column: column, referencedColumn: row.text(6))) }
        }
    }

    var isEmpty: Bool { keys.isEmpty }
    var sources: [TableRef] { Array(Set(keys.map(\.source))) }
    var parents: [TableRef] { Array(Set(keys.map(\.target))) }

    /// Drops the keys of tables that only look like one of `tables`, see
    /// `MySQLIntrospector.condition`.
    mutating func keep(touching tables: [TableRef]) {
        let asked = Set(tables.map(comparable))
        keys = keys.filter { asked.contains(comparable($0.source)) || asked.contains(comparable($0.target)) }
    }

    /// The same for the keys that `tables` have: the key of a look-alike may
    /// refer to one of them.
    mutating func keep(from tables: [TableRef]) {
        let asked = Set(tables.map(comparable))
        keys = keys.filter { asked.contains(comparable($0.source)) }
    }

    /// `rows`: schema, table, key, `DELETE_RULE`, `UPDATE_RULE`. MariaDB
    /// lists no rule to an account that may only read the table, so the
    /// actions of its keys stay unknown. A name is unique within its table
    /// only (MariaDB from 12.1: https://mariadb.com/kb/en/foreign-keys/).
    mutating func addActions(_ rows: [[BerryValue]]) {
        var rules: [[Name]: [BerryValue]] = [:]
        for row in rows {
            guard let schema = row.text(0), let table = row.text(1), let name = row.text(2) else { continue }
            rules[[schema, table, name].map { Name($0.utf8) }] = row
        }
        for index in keys.indices {
            let id = [keys[index].source.database ?? "", keys[index].source.name, keys[index].name].map { Name($0.utf8) }
            keys[index].onDelete = rules[id]?.text(3).flatMap(ForeignKeyAction.init(rawValue:))
            keys[index].onUpdate = rules[id]?.text(4).flatMap(ForeignKeyAction.init(rawValue:))
        }
    }

    mutating func markCut(by hidden: MySQLHiddenColumns) {
        for index in keys.indices where hidden.canCut(keys[index].pairs.map(\.column), of: keys[index].source.spelledOut) {
            keys[index].isWhole = false
        }
    }

    /// With `lower_case_table_names` 2, the default on macOS, tables are
    /// listed as they were created and InnoDB keeps names in lower case, on
    /// MariaDB the database's name
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html),
    /// so a key can spell its parent in another way than the list of tables.
    var mayMisspellParents: Bool { nameCase == 2 }

    /// `rows`: schema and table, as listed.
    mutating func respellParents(as rows: [[BerryValue]]) {
        var listed: [[Name]: TableRef] = [:]
        for row in rows {
            guard let schema = row.text(0), let table = row.text(1) else { continue }
            let ref = TableRef(database: schema, name: table)
            listed[comparable(ref)] = ref
        }
        for index in keys.indices { keys[index].target = listed[comparable(keys[index].target)] ?? keys[index].target }
    }

    var constraints: [ForeignKeyConstraint] {
        keys.map { key in
            ForeignKeyConstraint(
                source: key.source, target: key.target, name: key.name, ordinal: 0, pairs: key.pairs, isWhole: key.isWhole,
                onDelete: key.onDelete, onUpdate: key.onUpdate, isEnforced: true, isValidated: nil
            )
        }
    }

    /// What tells two tables apart on this server.
    private func comparable(_ table: TableRef) -> [Name] {
        [table.database ?? "", table.name].map { Name((nameCase == 0 ? $0 : $0.lowercased()).utf8) }
    }
}
