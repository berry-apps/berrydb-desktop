import BerryDriverKit

extension SQLServerIntrospector: TableRulesReading {
    /// One read of the catalog, as for a backup, of the objects that are
    /// still there. A definition the login may not see is NULL in the
    /// catalog, without an error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
    public func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        guard let found = try await catalog(of: refs) else { return [:] }
        return Self.rules(of: refs, in: found)
    }

    /// The first row counts where the server sends an object twice.
    static func rules(of refs: [TableRef], in found: SQLServerCatalog) -> [TableRef: TableRules] {
        let ids = Dictionary(
            found.objects.map { (TableRef(database: $0.schema, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var rules = Dictionary(
            found.objects.map { object in
                (object.id, TableRules(
                    viewText: object.isView ? object.definition : nil,
                    unknown: object.isView && object.definition == nil ? ["view_text"] : nil
                ))
            }, uniquingKeysWith: { first, _ in first }
        )
        let comments = Dictionary(
            found.properties.compactMap { property -> (String, String)? in
                guard property.name == "MS_Description", let object = property.object, property.levels.count == 6,
                      property.levels[4] == "COLUMN" else { return nil }
                return ("\(object).\(property.levels[5])", property.value)
            }, uniquingKeysWith: { first, _ in first }
        )
        // Four levels are the schema and the object, without a part of it
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addextendedproperty-transact-sql).
        let ownComments = Dictionary(
            found.properties.compactMap { property -> (Int64, String)? in
                guard property.name == "MS_Description", let object = property.object, property.levels.count == 4 else { return nil }
                return (object, property.value)
            }, uniquingKeysWith: { first, _ in first }
        )
        for object in found.objects {
            rules[object.id]?.systemNames = []
            rules[object.id]?.tableKind = object.kind
            rules[object.id]?.comment = ownComments[object.id] ?? ""
        }
        for index in found.indexes where index.isSystemNamed { rules[index.object]?.systemNames?.insert(index.name) }
        for key in found.foreignKeys where key.isSystemNamed { rules[key.object]?.systemNames?.insert(key.name) }
        for check in found.checks + found.unreadableChecks where check.isSystemNamed {
            rules[check.object]?.systemNames?.insert(check.name)
        }
        for object in found.objects {
            let options = [object.partitioning, object.isVersioned ? "SYSTEM_VERSIONING = ON" : nil].compactMap { $0 }
            if !options.isEmpty { rules[object.id]?.options = options }
        }
        for column in found.columns {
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
        for index in found.indexes {
            if let type = index.constraintType {
                rules[index.object]?.constraints.append(.init(
                    name: index.name, kind: type == "PK" ? .primaryKey : .unique, columns: index.columns.map(\.name)
                ))
            }
            rules[index.object]?.indexes.append(Self.index(index))
        }
        for check in found.checks + found.unreadableChecks {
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

    /// An index built without a place goes to that of the table
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql).
    public func indexProperties(of table: TableRef) async throws -> [String: [String]]? {
        let object = "OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name)))"
        let rows = try await connection.readCatalog(
            """
            SELECT i.name, CASE WHEN i.data_space_id <> t.data_space_id THEN 'ON ' + d.name END,
                   CASE WHEN s.no_recompute = 1 THEN 'STATISTICS_NORECOMPUTE = ON' END,
                   CASE WHEN INDEXPROPERTY(i.object_id, i.name, 'IsOptimizedForSequentialKey') = 1 THEN 'OPTIMIZE_FOR_SEQUENTIAL_KEY = ON' END,
                   (SELECT TOP (1) p.name FROM sys.extended_properties p
                    WHERE p.class = 7 AND p.major_id = i.object_id AND p.minor_id = i.index_id)
            FROM sys.indexes i
            JOIN sys.indexes t ON t.object_id = i.object_id AND t.index_id IN (0, 1)
            JOIN sys.data_spaces d ON d.data_space_id = i.data_space_id
            LEFT JOIN sys.stats s ON s.object_id = i.object_id AND s.stats_id = i.index_id
            WHERE i.object_id = \(object) AND i.name IS NOT NULL
            """, in: database
        )
        var properties: [String: [String]] = [:]
        for row in rows {
            if let name = row.text(0) { properties[name] = (1...4).compactMap { row.text($0) } }
        }
        return properties
    }

    /// A description is such a property, and belongs to the key as an object
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/extended-properties-catalog-views-sys-extended-properties).
    public func foreignKeyProperties(of table: TableRef) async throws -> [String: [String]]? {
        let object = "OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name)))"
        let rows = try await connection.readCatalog(
            """
            SELECT k.name, p.name FROM sys.foreign_keys k
            JOIN sys.extended_properties p ON p.class = 1 AND p.major_id = k.object_id AND p.minor_id = 0
            WHERE k.parent_object_id = \(object) ORDER BY k.name, p.name
            """, in: database
        )
        var properties: [String: [String]] = [:]
        for row in rows {
            if let name = row.text(0), let property = row.text(1) { properties[name, default: []].append(property) }
        }
        return properties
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
            ids += try await connection.readCatalog("SELECT id FROM (VALUES \(some)) v(id) WHERE id IS NOT NULL", in: database)
                .compactMap { $0.integer(0) }
        }
        guard !ids.isEmpty else { return nil }
        return try await SQLServerCatalogReader(connection: connection, database: database, objects: ids).table()
    }

    static func index(_ index: SQLServerCatalog.Index) -> TableRules.Index {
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
        rules.properties = index.options.isEmpty ? nil : index.options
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

extension SQLServerIntrospector: TableCheckReading {
    public var hasUniqueConstraints: Bool { true }

    /// A check that is off, was never run against the rows that were there or
    /// leaves out replication is another one when it is added anew.
    public func checks(of table: TableRef, in rules: TableRules) async throws -> [TableCheck]? {
        let checks = rules.constraints.filter { $0.kind == .check }
        guard !checks.isEmpty else { return [] }
        let object = "OBJECT_ID(\(objectName(schema: table.database ?? "dbo", name: table.name)))"
        let rows = try await connection.readCatalog(
            "SELECT name FROM sys.check_constraints WHERE parent_object_id = \(object) AND is_not_for_replication = 1", in: database
        )
        let notReplicated = Set(rows.compactMap { $0.text(0) })
        return checks.map { check in
            var extras: [String] = []
            if check.isEnforced == false { extras.append("NOCHECK CONSTRAINT") }
            if check.isEnforced != false, check.isValidated == false { extras.append("WITH NOCHECK") }
            if let name = check.name, notReplicated.contains(name) { extras.append("NOT FOR REPLICATION") }
            return TableCheck(name: check.name, condition: check.definition, extras: extras)
        }
    }
}
