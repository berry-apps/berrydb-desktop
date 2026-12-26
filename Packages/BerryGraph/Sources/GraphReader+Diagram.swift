import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation

extension GraphReader {
    /// Tables of the stored schema as a diagram.
    public struct StoredDiagram: Sendable {
        /// A table whose columns were not read yet is in it as `.loading`.
        public let model: DiagramModel
        /// False when a foreign key over several columns can be in `model` as
        /// several, because it is stored without a name and nothing else
        /// tells which columns belong together.
        public let hasWholeKeys: Bool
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
    /// The store has neither unique keys, which an index over only some of
    /// the rows cannot be told from, nor what a key does on delete and on
    /// update, nor whether it is enforced: the model has them as not known.
    /// Default values can hold data and no diagram shows them, so they are
    /// left out here.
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
        let details = rows.map { row -> TableDetail in
            let columns = definitions[ObjectKey(row)]?.columns ?? []
            return TableDetail(
                ref: TableRef(database: row.database, name: row.name),
                columns: columns.map {
                    ColumnInfo(name: $0.name, declaredType: $0.type, isNullable: $0.nullable, defaultValue: nil, isPrimaryKey: $0.primaryKey)
                },
                indexes: [], foreignKeys: []
            )
        }
        let relations = try store.currentSchemaRelations(
            profileID: profileID, sources: rows.map { (database: $0.database, name: $0.name) }
        )
        let keys = Self.foreignKeys(relations, definitions: definitions)
        var model = DiagramModel(details: details, constraints: keys.constraints)
        for index in model.tables.indices {
            let ref = model.tables[index].ref
            if definitions[ObjectKey(database: ref.database, name: ref.name)] == nil { model.tables[index].state = .loading }
        }
        return StoredDiagram(model: model, hasWholeKeys: keys.areWhole)
    }

    /// Puts the stored rows, one for each pair of columns, together to keys.
    ///
    /// Rows of one table with one constraint name are one key. SQLite reports
    /// no name, and neither do the drivers that read the keys table by table.
    /// On SQLite the columns that a key refers to are the primary key of
    /// the parent or have a unique index over exactly them
    /// (https://www.sqlite.org/foreignkeys.html#fk_indexes), so rows whose
    /// column has neither for itself belong to one key, unless a column is
    /// referred to twice and there are several such keys.
    ///
    /// - Parameter definitions: Those of the tables that were read. The
    ///   parent of a key can be another one.
    static func foreignKeys(
        _ rows: [SchemaRelationRecord], definitions: [ObjectKey: SchemaDefinition]
    ) -> (constraints: [ForeignKeyConstraint], areWhole: Bool) {
        struct Ends: Hashable {
            let source: ObjectKey
            let target: ObjectKey
            let name: String?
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
        for row in rows.sorted(by: { ($0.id ?? 0) < ($1.id ?? 0) }) {
            let ends = Ends(
                source: ObjectKey(database: row.srcDatabase, name: row.srcName),
                target: ObjectKey(database: row.dstDatabase, name: row.dstName), name: name(of: row)
            )
            if ends.name != nil {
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
            if name(of: group[0]) == nil, referenced.count < group.count {
                areWhole = false
                keys += group.map { [$0] }
            } else {
                keys.append(group)
            }
        }

        // The store keeps the name a key had when it was first seen, so a key
        // that was renamed can have the name of a later one. A name is given
        // once, or the second key would be taken for the first.
        var taken: Set<String> = []
        let constraints = keys.enumerated().map { ordinal, group -> ForeignKeyConstraint in
            let source = TableRef(database: group[0].srcDatabase, name: group[0].srcName)
            var label = name(of: group[0])
            if let known = label, !taken.insert(source.spelledOut + TableRef.separator + known.spelledOut).inserted { label = nil }
            return ForeignKeyConstraint(
                source: source, target: TableRef(database: group[0].dstDatabase, name: group[0].dstName), name: label, ordinal: ordinal,
                pairs: group.map { .init(column: $0.srcColumn, referencedColumn: $0.dstColumn.isEmpty ? nil : $0.dstColumn) },
                isEnforced: nil, isValidated: nil
            )
        }
        return (constraints, areWhole)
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
