import BerryDriverKit

extension SQLServerIntrospector: TableRulesReading {
    /// One read of the catalog, as for a backup, of the objects that are
    /// still there. A definition the login may not see is NULL in the
    /// catalog, without an error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
    public func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        let catalog = try await catalog(of: refs)
        guard let catalog else { return [:] }
        let ids = Dictionary(
            catalog.objects.map { (TableRef(database: $0.schema, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var rules = Dictionary(uniqueKeysWithValues: catalog.objects.map { object in
            (object.id, TableRules(
                viewText: object.isView ? object.definition : nil,
                unknown: object.isView && object.definition == nil ? ["view_text"] : nil
            ))
        })
        let comments = Dictionary(
            catalog.properties.compactMap { property -> (String, String)? in
                guard property.name == "MS_Description", let object = property.object, property.levels.count == 6,
                      property.levels[4] == "COLUMN" else { return nil }
                return ("\(object).\(property.levels[5])", property.value)
            }, uniquingKeysWith: { first, _ in first }
        )
        for column in catalog.columns {
            var facts = TableRules.Column(name: column.name)
            facts.collation = column.collation
            facts.comment = comments["\(column.object).\(column.name)"]
            facts.identity = column.identity.map { "IDENTITY(\($0))" }
            if let expression = column.computed {
                facts.generation = column.isPersisted ? .stored : .virtual
                // What the reader puts for one it was not given.
                if expression == "NULL" { facts.unknown = ["expression"] } else { facts.expression = expression }
            }
            if column.hasDefault, column.defaultConstraint != nil, column.defaultValue == nil {
                facts.unknown = (facts.unknown ?? []) + ["default"]
            }
            if !facts.isPlain { rules[column.object]?.columns.append(facts) }
        }
        for index in catalog.indexes {
            if let type = index.constraintType {
                rules[index.object]?.constraints.append(.init(
                    name: index.name, kind: type == "PK" ? .primaryKey : .unique, columns: index.columns.map(\.name)
                ))
            }
            rules[index.object]?.indexes.append(Self.index(index))
        }
        for check in catalog.checks + catalog.unreadableChecks {
            var constraint = TableRules.Constraint(
                name: check.name, kind: .check, definition: check.isReadable ? check.definition : nil
            )
            constraint.isEnforced = !check.isDisabled
            constraint.isValidated = !check.isNotTrusted
            constraint.unknown = check.isReadable ? nil : ["definition"]
            rules[check.object]?.constraints.append(constraint)
        }
        var result: [TableRef: TableRules] = [:]
        for ref in refs {
            let object = ids[TableRef(database: ref.database ?? "dbo", name: ref.name)]
            result[ref] = object.flatMap { rules[$0.id] }
        }
        return result
    }

    /// Nil when none of `refs` is there any more.
    func catalog(of refs: [TableRef]) async throws -> SQLServerCatalog? {
        let names = refs.map { "(OBJECT_ID(\(objectName(schema: $0.database ?? "dbo", name: $0.name))))" }
        guard !names.isEmpty else { return nil }
        // A VALUES list takes 1,000 rows at most
        // (https://learn.microsoft.com/en-us/sql/t-sql/queries/table-value-constructor-transact-sql).
        var ids: [Int64] = []
        for start in stride(from: 0, to: names.count, by: 1_000) {
            let some = names[start..<min(start + 1_000, names.count)].joined(separator: ", ")
            ids += try await connection.queryAll("SELECT id FROM (VALUES \(some)) v(id) WHERE id IS NOT NULL", in: database)
                .compactMap { $0.integer(0) }
        }
        guard !ids.isEmpty else { return nil }
        return try await SQLServerCatalogReader(connection: connection, database: database, objects: ids).table()
    }

    private static func index(_ index: SQLServerCatalog.Index) -> TableRules.Index {
        let method = switch index.type {
        case 1: "CLUSTERED"
        case 2: "NONCLUSTERED"
        case 5: "CLUSTERED COLUMNSTORE"
        case 6: "NONCLUSTERED COLUMNSTORE"
        case 7: "NONCLUSTERED HASH"
        default: ""
        }
        var rules = TableRules.Index(
            name: index.name, method: method.isEmpty ? nil : method, isUnique: index.isUnique,
            parts: index.columns.filter { !$0.isIncluded }.map { .init($0.name, options: $0.isDescending ? "DESC" : nil) }
        )
        let included = index.columns.filter(\.isIncluded).map(\.name)
        rules.included = included.isEmpty ? nil : included
        rules.filter = index.filter
        rules.isValid = index.isDisabled ? false : nil
        rules.unknown = index.hasFilter && index.filter == nil ? ["filter"] : nil
        return rules
    }
}

extension SQLServerIntrospector: ColumnDefinitionReading {
    public func columnDefinitions(of table: TableRef) async throws -> [ColumnDefinition] {
        try await catalog(of: [table])?.columns.map(Self.definition) ?? []
    }

    /// ALTER COLUMN refuses some of these attributes and resets others
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    static func definition(of column: SQLServerCatalog.Column) -> ColumnDefinition {
        var definition = ColumnDefinition(
            name: column.name, type: column.type, isNullable: column.isNullable, defaultValue: column.defaultValue
        )
        definition.collation = column.collation
        definition.defaultConstraint = column.defaultConstraint
        definition.isDefaultNamedByServer = column.defaultName == nil
        var attributes = column.otherAttributes
        if column.isSparse { attributes.append("SPARSE") }
        if column.isRowGUID { attributes.append("ROWGUIDCOL") }
        if column.isColumnSet { attributes.append("COLUMN_SET") }
        if column.baseType == "timestamp" { attributes.append("rowversion") }
        // A default object of its own, made by CREATE DEFAULT.
        if column.hasDefault, column.defaultConstraint == nil { attributes.append("sp_bindefault") }
        if column.computed != nil {
            definition.obstacle = .generated
        } else if let first = attributes.first {
            definition.obstacle = .attribute(first)
        } else if column.hasDefault, column.defaultValue == nil {
            definition.obstacle = .unreadable
        }
        return definition
    }
}
