import Foundation

/// The keys of a SQLite file, which libSQL keeps the same catalog as.
///
/// Each read is one `SELECT` over the pragmas' table-valued functions, which
/// take the schema as their last argument
/// (https://www.sqlite.org/pragma.html#pragfunc), so a libSQL server is asked
/// once instead of once per table. sqld 0.24.33 counts such a statement as a
/// read, like any other `SELECT`.
package struct SQLiteKeys: Sendable {
    /// Runs one query and returns its rows.
    package typealias Query = @Sendable (String) async throws -> [[BerryValue]]

    private let query: Query
    private let dialect: any SQLDialect

    package init(dialect: any SQLDialect, query: @escaping Query) {
        self.dialect = dialect
        self.query = query
    }

    /// The tables themselves; the listing of a driver may fingerprint them.
    ///
    /// SQLite reserves names that begin with `sqlite_`
    /// (https://www.sqlite.org/fileformat2.html#intschema). In LIKE an
    /// underscore stands for any character, so without the escape a table
    /// named `sqlitex` would be left out as well.
    package func tableRefs() async throws -> [TableRef] {
        try await query("SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
            .compactMap { $0.text(0).map { TableRef(name: $0) } }
    }

    // MARK: - Foreign keys

    /// SQLite keeps no list of the keys that point at a table, so finding
    /// them asks every table for its own. The pragma answers from the schema
    /// SQLite holds in memory: 5,000 tables took 17 ms with SQLite 3.54.
    package func foreignKeys(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        // A file is one namespace, so a scope has nothing to narrow.
        var condition = ""
        switch reach {
        case .touching(let tables):
            guard !tables.isEmpty else { return [] }
            condition = "AND (\(isOne(of: tables.map(\.name), "m.name")) OR \(isOne(of: tables.map(\.name), #"k."table""#)))"
        case .from(let tables):
            guard !tables.isEmpty else { return [] }
            condition = "AND \(isOne(of: tables.map(\.name), "m.name"))"
        case .inScope:
            break
        }
        let rows = try await query(
            """
            SELECT m.name, k.id, k.seq, k."table", k."from", k."to", k.on_delete, k.on_update
            FROM sqlite_schema m JOIN pragma_foreign_key_list(m.name, 'main') k
            WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' \(condition)
            ORDER BY m.name, k.id, k.seq
            """
        )
        let parents = try await parents(named: rows.compactMap { $0.text(3) })

        var keys: [ForeignKeyConstraint] = []
        var pairs: [ForeignKeyConstraint.Pair] = []
        for (index, row) in rows.enumerated() {
            guard let source = row.text(0), let id = row.integer(1), let position = row.integer(2),
                  let written = row.text(3), let column = row.text(4) else { continue }
            let parent = parents[Self.folded(written)]
            // Without the parent, what the key spells is all there is.
            let referenced = parent.map { $0.column(writtenAs: row.text(5), at: Int(position)) } ?? row.text(5)
            pairs.append(.init(column: column, referencedColumn: referenced))
            // The key ends where the next row starts another one.
            if rows.indices.contains(index + 1), rows[index + 1].integer(2) != 0 { continue }
            keys.append(ForeignKeyConstraint(
                source: TableRef(name: source), target: TableRef(name: parent?.name ?? written), ordinal: Int(id),
                pairs: pairs,
                onDelete: row.text(6).flatMap(ForeignKeyAction.init(rawValue:)),
                onUpdate: row.text(7).flatMap(ForeignKeyAction.init(rawValue:)),
                isEnforced: nil, isValidated: nil
            ))
            pairs = []
        }
        return keys
    }

    /// The pragma reports a parent's name and columns as the `REFERENCES`
    /// clause spells them, and no column at all when the clause names none
    /// and means the primary key
    /// (https://www.sqlite.org/foreignkeys.html).
    private struct Parent {
        let name: String
        var columns: [[UInt8]: String] = [:]
        /// By the position in the key, from 0 as `foreign_key_list` counts.
        var primaryKey: [Int: String] = [:]

        /// A column the parent does not have keeps the name it was given:
        /// SQLite accepts such a key and refuses the first write under it.
        func column(writtenAs written: String?, at position: Int) -> String? {
            guard let written else { return primaryKey[position] }
            return columns[SQLiteKeys.folded(written)] ?? written
        }
    }

    /// The tables and views among `names`, by folded name. Of a view and a
    /// virtual table only the name is read: neither can be the parent of a
    /// key that works, and asking for the columns fails the whole read when
    /// the view selects from a table that is gone or the module of the
    /// virtual table is not loaded. `table_xinfo` also lists generated
    /// columns.
    private func parents(named names: [String]) async throws -> [[UInt8]: Parent] {
        guard !names.isEmpty else { return [:] }
        let rows = try await query(
            """
            SELECT m.name, c.name, c.pk
            FROM sqlite_schema m LEFT JOIN pragma_table_xinfo(
                CASE WHEN m.type = 'table' AND m.sql NOT LIKE 'CREATE VIRTUAL TABLE %' THEN m.name END, 'main'
            ) c
            WHERE m.type IN ('table', 'view') AND \(isOne(of: names, "m.name"))
            """
        )
        var parents: [[UInt8]: Parent] = [:]
        for row in rows {
            guard let table = row.text(0) else { continue }
            var parent = parents[Self.folded(table)] ?? Parent(name: table)
            if let column = row.text(1) {
                parent.columns[Self.folded(column)] = column
                if let position = row.integer(2), position > 0 { parent.primaryKey[Int(position) - 1] = column }
            }
            parents[Self.folded(table)] = parent
        }
        return parents
    }

    /// NOCASE folds ASCII letters only
    /// (https://www.sqlite.org/datatype3.html#collating_sequences), which is
    /// how SQLite itself matches the name of a table.
    private func isOne(of names: [String], _ column: String) -> String {
        let folded = Set(names.map(Self.folded))
        let list = folded.map { dialect.stringLiteral(String(decoding: $0, as: UTF8.self)) }.sorted()
        return "\(column) COLLATE NOCASE IN (\(list.joined(separator: ", ")))"
    }

    /// The name's bytes with ASCII capitals lowered. Bytes and not a
    /// `String`, which would take two Unicode forms of a name for one.
    private static func folded(_ name: String) -> [UInt8] {
        name.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }

    // MARK: - Unique keys

    /// The primary key from the rows of `PRAGMA table_info`, which holds each
    /// column's place in it, or 0. An `INTEGER PRIMARY KEY` has no index that
    /// could list it.
    private static func primaryKey(columns rows: [[BerryValue]]) -> UniqueKey? {
        let columns = rows
            .compactMap { row in row.integer(5).flatMap { place in row.text(1).map { (place: place, name: $0) } } }
            .filter { $0.place > 0 }
            .sorted { $0.place < $1.place }
        return columns.isEmpty ? nil : UniqueKey(name: nil, columns: columns.map(\.name))
    }

    /// Whether a row of `PRAGMA index_list` is a unique index over every
    /// row. The primary key's own index is not one here: `primaryKey` has it.
    private static func mayBeUniqueKey(index row: [BerryValue]) -> Bool {
        row.integer(2) == 1 && row.integer(4) == 0 && row.text(3) != "pk"
    }

    /// The primary key and the unique indexes of a table. `infos` holds the
    /// rows of `PRAGMA index_info` by index name; nil when one is missing
    /// that could be a key, since the table's keys are then not known.
    package static func uniqueKeys(
        columns: [[BerryValue]], indexes: [[BerryValue]], infos: [String: [[BerryValue]]]
    ) -> [UniqueKey]? {
        var keys = primaryKey(columns: columns).map { [$0] } ?? []
        for index in indexes where mayBeUniqueKey(index: index) {
            guard let name = index.text(1), let info = infos[name] else { return nil }
            if let key = uniqueKey(index: index, info: info) { keys.append(key) }
        }
        return keys
    }

    /// The key behind such an index, nil when `PRAGMA index_info` lists an
    /// expression in it, which has no name. The name SQLite makes up for the
    /// index of a constraint is not one anybody gave the key.
    private static func uniqueKey(index row: [BerryValue], info: [[BerryValue]]) -> UniqueKey? {
        let columns = info.compactMap { $0.text(2) }
        guard mayBeUniqueKey(index: row), !columns.isEmpty, columns.count == info.count else { return nil }
        return UniqueKey(name: row.text(3) == "c" ? row.text(1) : nil, columns: columns)
    }
}

package extension TableDetail {
    /// The table with its column marked as never NULL when it is the ID of
    /// the row. SQLite's catalog says that such a column may be NULL, as it
    /// was not declared NOT NULL.
    ///
    /// That is a primary key of the one type INTEGER, unless it was declared
    /// as INTEGER PRIMARY KEY DESC, which makes it an ordinary column that
    /// can hold NULL, like a primary key of any other type
    /// (https://www.sqlite.org/lang_createtable.html#rowid). Only an ordinary
    /// column needs an index to be a key. With UNIQUE beside it the row's ID
    /// has such an index too and stays as the catalog says.
    func markingRowID() -> TableDetail {
        let keys = columns.filter(\.isPrimaryKey)
        guard keys.count == 1, let key = keys.first, key.declaredType.caseInsensitiveCompare("INTEGER") == .orderedSame,
              !indexes.contains(where: { $0.name.hasPrefix("sqlite_autoindex_") && $0.columns == [key.name] })
        else { return self }
        let marked = columns.map { column in
            guard column.isPrimaryKey else { return column }
            return ColumnInfo(
                name: column.name, declaredType: column.declaredType, isNullable: false, defaultValue: column.defaultValue,
                isPrimaryKey: true
            )
        }
        return TableDetail(ref: ref, columns: marked, indexes: indexes, foreignKeys: foreignKeys, uniqueKeys: uniqueKeys)
    }
}
