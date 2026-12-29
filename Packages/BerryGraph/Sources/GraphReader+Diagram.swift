import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation

extension GraphReader {
    /// Tables of the stored schema, or of a snapshot, as a diagram.
    ///
    /// Default values, checks and comments can hold data and no diagram shows
    /// them, so they are left out.
    public struct StoredDiagram: Sendable {
        /// A table whose columns were not read is in it as `.loading`.
        public let model: DiagramModel
        /// False when a foreign key over several columns can be in `model` as
        /// several, because it is stored without a name and nothing else
        /// tells which columns belong together. Of a snapshot, false when keys
        /// can be missing for that reason (`SchemaSnapshot.Object.unrecorded`).
        public let hasWholeKeys: Bool

        /// The tables and views of `snapshot`, such as those of an earlier
        /// version. A table whose rules were not read has no foreign keys, and
        /// one whose indexes were not recorded has no known `uniqueKeys`.
        public init(of snapshot: SchemaSnapshot) {
            var definitions: [ObjectKey: SchemaDefinition] = [:], rules: [ObjectKey: TableRules] = [:]
            var unrecorded: [ObjectKey: Set<String>] = [:]
            let objects = snapshot.objects.map { object -> ObjectKey in
                let key = ObjectKey(database: object.key.database, name: object.key.name)
                definitions[key] = object.definition
                rules[key] = object.rules
                unrecorded[key] = object.unrecorded
                return key
            }
            self.init(of: objects, definitions: definitions, relations: nil, rules: rules, unrecorded: unrecorded, on: snapshot.engine)
        }

        /// - Parameters:
        ///   - relations: The rows that say which foreign keys there are, or
        ///     nil where the rules say it.
        ///   - rules: Those of the objects and of the tables they refer to.
        ///   - unrecorded: What `rules` leaves out without saying so, named as
        ///     in `SchemaSnapshot.Object.unrecorded`.
        init(
            of objects: [ObjectKey], definitions: [ObjectKey: SchemaDefinition], relations: [SchemaRelationRecord]?,
            rules: [ObjectKey: TableRules], unrecorded: [ObjectKey: Set<String>], on engine: SchemaSnapshot.Engine?
        ) {
            let details = objects.map { object -> TableDetail in
                let columns = definitions[object]?.columns ?? [], indexes = definitions[object]?.indexes ?? []
                let hidden = (unrecorded[object] ?? []).union(rules[object]?.unknown ?? [])
                let hasIndexes = !hidden.contains("indexes")
                let detail = TableDetail(
                    ref: TableRef(database: object.database, name: object.name),
                    columns: columns.map {
                        ColumnInfo(name: $0.name, declaredType: $0.type, isNullable: $0.nullable, defaultValue: nil, isPrimaryKey: $0.primaryKey)
                    },
                    indexes: indexes.map { IndexInfo(name: $0.name, isUnique: $0.unique, columns: $0.columns) },
                    foreignKeys: [], uniqueKeys: hasIndexes ? rules[object]?.uniqueKeys(of: columns, on: engine) : nil
                )
                return engine == .sqlite ? detail.markingRowID() : detail
            }
            let keys = GraphReader.foreignKeys(relations, of: objects, definitions: definitions, rules: rules)
            var model = DiagramModel(details: details, constraints: keys.constraints)
            for index in model.tables.indices {
                let ref = model.tables[index].ref
                if definitions[ObjectKey(database: ref.database, name: ref.name)] == nil { model.tables[index].state = .loading }
            }
            for object in objects where rules[object]?.unknown?.contains("foreign_keys") == true {
                model.tablesWithHiddenKeys.insert(DiagramNodeID(TableRef(database: object.database, name: object.name)))
            }
            self.model = model
            hasWholeKeys = keys.areWhole && !unrecorded.values.contains { $0.contains("foreign_keys") }
        }
    }

    /// Every current table and view by name, ordered by namespace, name and
    /// kind.
    public func objectKeys(profileID: UUID) throws -> [SchemaObjectKey] {
        try store.currentSchemaObjectNames(profileID: profileID).map {
            SchemaObjectKey(database: $0.database, name: $0.name, kind: $0.kind)
        }
    }

    /// The diagram of `objects` as they are stored. It costs what those hold,
    /// not what the schema does. One that is no longer stored is left out.
    ///
    /// Which columns are unique, what a key does on delete and on update and
    /// whether it is enforced come from the stored rules. A table whose rules
    /// were not read has none of it: its `uniqueKeys` are nil.
    public func diagram(profileID: UUID, of objects: [SchemaObjectKey]) throws -> StoredDiagram {
        let wanted = Set(objects)
        // An entry is split at its last dot, so a name with a dot in it is
        // looked up alone and the filter below picks its schema.
        let names = objects.map { object in
            guard let database = object.database, !object.name.contains(".") else { return object.name }
            return "\(database).\(object.name)"
        }
        var rows: [SchemaObjectRecord] = []
        var offset = 0, total = 1
        while offset < total {
            let page = try store.currentSchemaObjects(profileID: profileID, names: names, offset: offset, limit: Self.maximumPageSize)
            guard !page.rows.isEmpty else { break }
            rows += page.rows.filter { wanted.contains(SchemaObjectKey(database: $0.database, name: $0.name, kind: $0.kind)) }
            offset += page.rows.count
            total = page.total
        }

        var definitions: [ObjectKey: SchemaDefinition] = [:]
        for row in rows { definitions[ObjectKey(row)] = Self.definition(of: row) }
        let relations = try store.currentSchemaRelations(
            profileID: profileID, sources: rows.map { (database: $0.database, name: $0.name) }
        )
        // A key to a table with periods is known by the rules of that table.
        var rules: [ObjectKey: TableRules] = [:]
        let ruled = Set(rows.map(\.name) + relations.map(\.dstName))
        for record in try store.schemaRules(profileID: profileID, names: Array(ruled)) {
            rules[ObjectKey(database: record.database, name: record.name)] = TableRules(json: record.rules)
        }
        let driver = try store.allProfiles().first { $0.id == profileID }?.driver

        return StoredDiagram(
            of: rows.map { ObjectKey($0) }, definitions: definitions, relations: relations, rules: rules,
            unrecorded: [:], on: driver.flatMap { SchemaSnapshot.Engine(driver: $0) }
        )
    }

    /// Puts the stored rows, one for each pair of columns, together to keys.
    ///
    /// Rows of one table with one `keyID` are one key. An unnamed key that an
    /// earlier version stored has neither that nor a name, as on SQLite.
    /// On SQLite the columns that a key refers to are the primary key of
    /// the parent or have a unique index over exactly them
    /// (https://www.sqlite.org/foreignkeys.html#fk_indexes), so rows whose
    /// column has neither for itself belong to one key, unless a column is
    /// referred to twice and there are several such keys.
    ///
    /// The rows say which keys there are, since a pass reads the rules after
    /// them and can be stopped in between. What a key does comes from the
    /// rule that says the same of its columns.
    ///
    /// - Parameters:
    ///   - rows: Nil where none are kept. The rules are then of the same time
    ///     as the definitions and say by themselves which keys there are.
    ///   - sources: The tables that `rows` were read for.
    ///   - definitions: Those of the tables that were read. The parent of a key
    ///     can be another one.
    ///   - rules: Those of the sources and of the parents.
    static func foreignKeys(
        _ rows: [SchemaRelationRecord]?, of sources: [ObjectKey], definitions: [ObjectKey: SchemaDefinition],
        rules: [ObjectKey: TableRules]
    ) -> (constraints: [ForeignKeyConstraint], areWhole: Bool) {
        struct Ends: Hashable {
            let source: ObjectKey
            let target: ObjectKey
            let key: String?
        }
        var groups: [[SchemaRelationRecord]] = []
        var places: [Ends: Int] = [:]
        // Those without a name to a parent that was not read.
        var unclear: Set<Ends> = []
        var areWhole = true
        func add(_ row: SchemaRelationRecord, to ends: Ends) {
            if let place = places[ends] {
                groups[place].append(row)
            } else {
                places[ends] = groups.count
                groups.append([row])
            }
        }

        // The rows of one key were written one after the other.
        for row in (rows ?? []).sorted(by: { ($0.id ?? 0) < ($1.id ?? 0) }) {
            let ends = Ends(
                source: ObjectKey(database: row.srcDatabase, name: row.srcName),
                target: ObjectKey(database: row.dstDatabase, name: row.dstName), key: key(of: row)
            )
            if ends.key != nil {
                add(row, to: ends)
            } else if let parent = definitions[ends.target] {
                if parent.canBeReferenced(by: row.dstColumn) { groups.append([row]) } else { add(row, to: ends) }
            } else {
                if !unclear.insert(ends).inserted { areWhole = false }
                groups.append([row])
            }
        }

        var keys: [[SchemaRelationRecord]] = []
        for group in groups {
            let referenced = Set(group.map { $0.dstColumn.lowercased() })
            if key(of: group[0]) == nil, referenced.count < group.count {
                areWhole = false
                keys += group.map { [$0] }
            } else {
                keys.append(group.sorted { $0.position < $1.position })
            }
        }

        // The store keeps the name a key had when it was first seen, so a key
        // that was renamed can have the name of a later one. A name is given
        // once, or the second key would be taken for the first.
        var taken: Set<String> = []
        func free(_ name: String?, of source: TableRef) -> String? {
            guard let name, taken.insert(source.spelledOut + TableRef.separator + name.spelledOut).inserted else { return nil }
            return name
        }
        func matchesPeriod(_ rule: TableRules.ForeignKey) -> Bool {
            guard let parent = rule.referencedTable else { return false }
            return rules[ObjectKey(database: rule.referencedSchema, name: parent)]?.hasPeriods(in: rule.referencedColumns) ?? false
        }
        var unused: [ObjectKey: [TableRules.ForeignKey]] = [:]
        for object in sources { unused[object] = rules[object]?.foreignKeys }
        var constraints: [ForeignKeyConstraint] = []
        // The columns of keys that no rule says the same of.
        var unmatched: [ObjectKey: Set<[String]>] = [:]
        for group in keys {
            let first = group[0]
            let object = ObjectKey(database: first.srcDatabase, name: first.srcName)
            let source = TableRef(database: first.srcDatabase, name: first.srcName)
            let own = unused[object] ?? []
            let same = own.indices.filter { own[$0].says(group) }
            if let place = same.first(where: { own[$0].name == name(of: first) }) ?? same.first {
                let rule = own[place]
                unused[object]?.remove(at: place)
                constraints.append(rule.constraint(
                    of: source, name: free(rule.name, of: source), ordinal: constraints.count, matchesPeriod: matchesPeriod(rule)
                ))
            } else {
                unmatched[object, default: []].insert(group.map(\.srcColumn))
                constraints.append(ForeignKeyConstraint(
                    source: source, target: TableRef(database: first.dstDatabase, name: first.dstName),
                    name: free(name(of: first), of: source), ordinal: constraints.count,
                    pairs: group.map { .init(column: $0.srcColumn, referencedColumn: $0.dstColumn.isEmpty ? nil : $0.dstColumn) },
                    isEnforced: nil, isValidated: nil
                ))
            }
        }
        // No row is stored for a key whose parent the account may not see, or
        // whose parent does not exist and so has no columns to pair. One over
        // the columns of an unmatched key can be that key, stored when the
        // account saw the parent.
        for object in sources {
            let unpaired = (unused[object] ?? []).filter { rows == nil || !$0.namesItsPairs }
            guard !unpaired.isEmpty else { continue }
            let source = TableRef(database: object.database, name: object.name)
            for rule in unpaired where unmatched[object]?.contains(rule.columns) != true {
                constraints.append(rule.constraint(
                    of: source, name: free(rule.name, of: source), ordinal: constraints.count, matchesPeriod: matchesPeriod(rule)
                ))
            }
        }
        return (constraints, areWhole)
    }

    private static func key(of row: SchemaRelationRecord) -> String? {
        row.keyID.isEmpty ? name(of: row) : row.keyID
    }

    private static func name(of row: SchemaRelationRecord) -> String? {
        row.constraintName.flatMap { $0.isEmpty ? nil : $0 }
    }
}

private extension SchemaDefinition {
    /// Whether a foreign key can refer to `column` and to no other column
    /// with it. True for one that is not here: nothing is known about it.
    func canBeReferenced(by column: String) -> Bool {
        let wanted = column.lowercased()
        guard columns.contains(where: { $0.name.lowercased() == wanted }) else { return true }
        let primary = columns.filter(\.primaryKey).map { $0.name.lowercased() }
        if primary == [wanted] { return true }
        return indexes.contains { index in index.unique && index.columns.map { $0.lowercased() } == [wanted] }
    }
}

extension TableRules {
    /// The keys that `TableDetail.uniqueKeys` has for the table: those of the
    /// indexes that keep two rows from agreeing on whole columns.
    func uniqueKeys(of columns: [SchemaDefinition.Column], on engine: SchemaSnapshot.Engine?) -> [UniqueKey] {
        var keys: [UniqueKey] = []
        if engine == .sqlite {
            // The ID of the row has no index, and that of a table WITHOUT
            // ROWID is not in the catalog. The statement can spell a column
            // in other letters than the table does.
            let marked = columns.filter(\.primaryKey).map(\.name)
            let declared = constraints.first { $0.kind == .primaryKey }?.columns ?? []
            let ordered = declared.compactMap { name in marked.first { $0.lowercased() == name.lowercased() } }
            if !marked.isEmpty { keys.append(UniqueKey(name: nil, columns: Set(ordered) == Set(marked) ? ordered : marked)) }
        }
        for index in indexes where index.isWhole(on: engine) {
            // SQLite makes up this name for the index of a constraint
            // (https://www.sqlite.org/fileformat2.html#intschema).
            let isNamed = !index.name.hasPrefix("sqlite_autoindex_")
            keys.append(UniqueKey(name: isNamed ? index.name : nil, columns: index.parts.map(\.text)))
        }
        return keys
    }
}

private extension TableRules {
    /// Whether the key over `columns` is WITHOUT OVERLAPS. PostgreSQL takes a
    /// foreign key to it with PERIOD only, and such a foreign key to no other
    /// (https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/tablecmds.c,
    /// `ATAddForeignKeyConstraint`), so this says it of the foreign key.
    func hasPeriods(in columns: [String]) -> Bool {
        constraints.contains { key in
            guard key.kind == .primaryKey || key.kind == .unique, Set(key.columns ?? []) == Set(columns) else { return false }
            return key.definition?.contains(" WITHOUT OVERLAPS)") == true
        }
    }
}

private extension TableRules.Index {
    /// Whether it is unique over every row and whole columns.
    func isWhole(on engine: SchemaSnapshot.Engine?) -> Bool {
        // MySQL marks an invisible index like this and goes on enforcing it
        // (https://dev.mysql.com/doc/refman/8.4/en/invisible-indexes.html).
        let isEnforced = isValid != false || engine?.family == .mysql
        guard isUnique, isEnforced, filter == nil, unknown == nil, !parts.isEmpty else { return false }
        // MySQL's option for the first characters of a column is `(10)`.
        return parts.allSatisfy { $0.isExpression != true && $0.options?.hasPrefix("(") != true }
    }
}

extension TableRules.ForeignKey {
    fileprivate var namesItsPairs: Bool { referencedTable != nil && referencedColumns.count == columns.count }

    /// Whether the rows, one for each pair of columns, are this key. SQLite
    /// can report the referenced column as the key spells it.
    fileprivate func says(_ rows: [SchemaRelationRecord]) -> Bool {
        referencedTable == rows[0].dstName && referencedSchema == rows[0].dstDatabase && columns == rows.map(\.srcColumn)
            && referencedColumns.map { $0.lowercased() } == rows.map { $0.dstColumn.lowercased() }
    }

    func constraint(of source: TableRef, name: String?, ordinal: Int, matchesPeriod: Bool) -> ForeignKeyConstraint {
        let areNamed = namesItsPairs
        let pairs = columns.indices.map { place -> ForeignKeyConstraint.Pair in
            .init(column: columns[place], referencedColumn: areNamed ? referencedColumns[place] : nil)
        }
        let target = referencedTable.map { TableRef(database: referencedSchema, name: $0) }
        let delete = Self.action(onDelete), update = Self.action(onUpdate)
        return ForeignKeyConstraint(
            source: source, target: target ?? ForeignKeyConstraint.unknownTarget, name: name, ordinal: ordinal,
            pairs: pairs,
            onDelete: delete?.action, onDeleteColumns: delete?.columns, onUpdate: update?.action,
            isEnforced: isEnforced, isValidated: isValidated, matchesPeriod: matchesPeriod
        )
    }

    /// The action, and the columns it sets where they stand behind it, as in
    /// `SET NULL (a, b)`.
    private static func action(_ words: String?) -> (action: ForeignKeyAction, columns: [String]?)? {
        guard let words else { return nil }
        if let action = ForeignKeyAction(rawValue: words) { return (action, nil) }
        guard words.hasSuffix(")"), let action = ForeignKeyAction.allCases.first(where: { words.hasPrefix($0.rawValue + " (") })
        else { return nil }
        let list = words.dropFirst(action.rawValue.count + 2).dropLast()
        return (action, list.components(separatedBy: ", "))
    }
}
