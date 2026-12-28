import BerryDriverKit
import Foundation

// MARK: - The statements of one table

extension SQLServerCatalog {
    private static let dialect = SQLServerDialect()

    private static func quoted(_ name: String) -> String { dialect.quoteIdentifier(name) }
    static func qualified(_ schema: String, _ name: String) -> String { "\(quoted(schema)).\(quoted(name))" }
    static func name(of object: Object) -> String { qualified(object.schema, object.name) }

    func parts(of table: Object) -> TableDDLParts {
        let own = indexes.filter { $0.object == table.id }
        let keys = own.filter { $0.constraintType != nil }
        return TableDDLParts(
            create: createTable(table, constraints: []),
            indexes: Self.clusteredFirst(own.filter { $0.constraintType == nil }).flatMap { Self.createIndex($0, on: table) },
            constraints: Self.clusteredFirst(keys).map { "ALTER TABLE \(Self.name(of: table)) ADD \(Self.definition(of: $0))" }
                + checks.filter { $0.object == table.id }.flatMap { Self.add($0, to: table) },
            foreignKeys: foreignKeys.filter { $0.object == table.id }.flatMap { Self.add($0, to: table) },
            details: keys.filter(\.isDisabled).map { Self.disable($0, on: table) } + properties.filter { $0.object == table.id }.map(Self.add)
        )
    }

    /// The whole table as one text to read, with its constraints inside
    /// CREATE TABLE. A disabled constraint, or one that existing rows were
    /// not checked for, can only be added to a table that is there.
    func text(of table: Object) -> String {
        let keys = Self.clusteredFirst(indexes.filter { $0.object == table.id && $0.constraintType != nil }).map(Self.definition)
        let checks = checks.filter { $0.object == table.id }, foreignKeys = foreignKeys.filter { $0.object == table.id }
        var parts = self.parts(of: table)
        parts.create = createTable(
            table, constraints: keys + checks.filter { !$0.isDisabled && !$0.isNotTrusted }.map(Self.definition)
                + foreignKeys.filter { !$0.isDisabled && !$0.isNotTrusted }.map(Self.definition)
        )
        parts.constraints = checks.filter { $0.isDisabled || $0.isNotTrusted }.flatMap { Self.add($0, to: table) }
        parts.foreignKeys = foreignKeys.filter { $0.isDisabled || $0.isNotTrusted }.flatMap { Self.add($0, to: table) }
        return parts.statements.map { $0 + ";" }.joined(separator: "\n\n")
    }

    /// Making a clustered index moves every row and every other index with
    /// it, so it goes first.
    private static func clusteredFirst(_ indexes: [Index]) -> [Index] {
        let isClustered: (Index) -> Bool = { $0.type == 1 || $0.type == 5 }
        return indexes.filter(isClustered) + indexes.filter { !isClustered($0) }
    }

    private func createTable(_ table: Object, constraints: [String]) -> String {
        let lines = columns.filter { $0.object == table.id }.map(Self.definition) + constraints
        return "CREATE TABLE \(Self.name(of: table)) (\n\(lines.map { "    " + $0 }.joined(separator: ",\n"))\n)"
            + (table.dataCompression.map { "\nWITH (DATA_COMPRESSION = \($0))" } ?? "")
    }

    /// NULL is written out: without it the ANSI_NULL_DFLT_ON of the session
    /// that runs the file decides
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-null-dflt-on-transact-sql).
    private static func definition(of column: Column) -> String {
        let name = quoted(column.name)
        if let computed = column.computed {
            guard column.isPersisted else { return "\(name) AS \(computed)" }
            return "\(name) AS \(computed) PERSISTED" + (column.isNullable ? "" : " NOT NULL")
        }
        if column.isColumnSet { return "\(name) xml COLUMN_SET FOR ALL_SPARSE_COLUMNS" }
        var sql = "\(name) \(column.type)"
        if let collation = column.collation { sql += " COLLATE \(collation)" }
        if column.isSparse { sql += " SPARSE" }
        if let identity = column.identity {
            sql += " IDENTITY(\(identity))" + (column.isNotForReplication ? " NOT FOR REPLICATION" : "")
        }
        if column.isRowGUID { sql += " ROWGUIDCOL" }
        sql += column.isNullable ? " NULL" : " NOT NULL"
        if let value = column.defaultValue {
            sql += (column.defaultName.map { " CONSTRAINT \(quoted($0))" } ?? "") + " DEFAULT \(value)"
        }
        return sql
    }

    /// A name the server made up is left out, so that the server makes up
    /// another, as it did for the original.
    private static func constraint(_ name: String, isSystemNamed: Bool) -> String {
        isSystemNamed ? "" : "CONSTRAINT \(quoted(name)) "
    }

    private static func list(_ columns: [IndexColumn]) -> String {
        columns.map { quoted($0.name) + ($0.isDescending ? " DESC" : "") }.joined(separator: ", ")
    }

    private static func with(_ options: [String]) -> String {
        options.isEmpty ? "" : " WITH (\(options.joined(separator: ", ")))"
    }

    private static func definition(of key: Index) -> String {
        constraint(key.name, isSystemNamed: key.isSystemNamed)
            + (key.constraintType == "PK" ? "PRIMARY KEY" : "UNIQUE") + (key.type == 1 ? " CLUSTERED" : " NONCLUSTERED")
            + " (\(list(key.columns)))" + with(key.options)
    }

    private static func definition(of check: Check) -> String {
        constraint(check.name, isSystemNamed: check.isSystemNamed)
            + "CHECK \(check.isNotForReplication ? "NOT FOR REPLICATION " : "")\(check.definition)"
    }

    private static func definition(of key: ForeignKey) -> String {
        constraint(key.name, isSystemNamed: key.isSystemNamed)
            + "FOREIGN KEY (\(key.columns.map(quoted).joined(separator: ", "))) "
            + "REFERENCES \(key.referencedTable) (\(key.referencedColumns.map(quoted).joined(separator: ", ")))"
            + (key.onDelete == "NO ACTION" ? "" : " ON DELETE \(key.onDelete)")
            + (key.onUpdate == "NO ACTION" ? "" : " ON UPDATE \(key.onUpdate)")
            + (key.isNotForReplication ? " NOT FOR REPLICATION" : "")
    }

    private static func add(_ check: Check, to table: Object) -> [String] {
        var check = check
        // It is disabled by its name.
        if check.isDisabled { check.isSystemNamed = false }
        return add(definition(of: check), named: check.name, to: table, trusted: !check.isNotTrusted, disabled: check.isDisabled)
    }

    private static func add(_ key: ForeignKey, to table: Object) -> [String] {
        var key = key
        if key.isDisabled { key.isSystemNamed = false }
        return add(definition(of: key), named: key.name, to: table, trusted: !key.isNotTrusted, disabled: key.isDisabled)
    }

    /// WITH NOCHECK keeps rows the source has though the constraint refuses
    /// them
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql#with-check--with-nocheck).
    private static func add(_ definition: String, named name: String, to table: Object, trusted: Bool, disabled: Bool) -> [String] {
        let alter = "ALTER TABLE \(Self.name(of: table))"
        return ["\(alter) WITH \(trusted ? "CHECK" : "NOCHECK") ADD \(definition)"]
            + (disabled ? ["\(alter) NOCHECK CONSTRAINT \(quoted(name))"] : [])
    }

    static func createIndex(_ index: Index, on table: Object) -> [String] {
        let target = "\(quoted(index.name)) ON \(name(of: table))"
        var sql: String
        switch index.type {
        case 5: sql = "CREATE CLUSTERED COLUMNSTORE INDEX \(target)"
        case 6: sql = "CREATE NONCLUSTERED COLUMNSTORE INDEX \(target) (\(list(index.columns)))"
        default:
            let included = index.columns.filter(\.isIncluded)
            sql = "CREATE \(index.isUnique ? "UNIQUE " : "")\(index.type == 1 ? "CLUSTERED" : "NONCLUSTERED") INDEX \(target) "
                + "(\(list(index.columns.filter { !$0.isIncluded })))"
            if !included.isEmpty { sql += " INCLUDE (\(list(included)))" }
        }
        if let filter = index.filter { sql += " WHERE \(filter)" }
        return [sql + with(index.options)] + (index.isDisabled ? [disable(index, on: table)] : [])
    }

    private static func disable(_ index: Index, on table: Object) -> String {
        "ALTER INDEX \(quoted(index.name)) ON \(name(of: table)) DISABLE"
    }

    static func add(_ property: Property) -> String {
        let levels = property.levels.map(dialect.stringLiteral).joined(separator: ", ")
        return "EXEC sys.sp_addextendedproperty \(dialect.stringLiteral(property.name)), \(dialect.stringLiteral(property.value))"
            + (levels.isEmpty ? "" : ", \(levels)")
    }

    // MARK: - Other objects

    func createStatement(of type: UserType) -> String? {
        let name = Self.qualified(type.schema, type.name)
        guard let table = type.table else {
            return type.base.map { "CREATE TYPE \(name) FROM \($0) \(type.isNullable ? "NULL" : "NOT NULL")" }
        }
        // A constraint of a table type takes no name
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-type-transact-sql).
        let lines = columns.filter { $0.object == table }.map { column in
            var column = column
            column.defaultName = nil
            return Self.definition(of: column)
        } + indexes.filter { $0.object == table }.map { index in
            var index = index
            index.isSystemNamed = true
            guard index.constraintType == nil else { return Self.definition(of: index) }
            return "INDEX \(Self.quoted(index.name))\(index.isUnique ? " UNIQUE" : "")"
                + "\(index.type == 1 ? " CLUSTERED" : " NONCLUSTERED") (\(Self.list(index.columns.filter { !$0.isIncluded })))"
        } + checks.filter { $0.object == table }.map { "CHECK \($0.definition)" }
        return "CREATE TYPE \(name) AS TABLE (\n\(lines.map { "    " + $0 }.joined(separator: ",\n"))\n)"
    }

    static func createSequence(_ sequence: Sequence) -> String {
        "CREATE SEQUENCE \(qualified(sequence.schema, sequence.name)) AS \(sequence.type) START WITH \(sequence.start) "
            + "INCREMENT BY \(sequence.increment) MINVALUE \(sequence.minimum) MAXVALUE \(sequence.maximum)"
            + (sequence.isCycling ? " CYCLE" : "")
            + (sequence.isCached ? sequence.cacheSize.map { " CACHE \($0)" } ?? "" : " NO CACHE")
    }

    /// Two settings are kept with the object when it is made
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-quoted-identifier-transact-sql).
    /// They are written for every object: a statement has to stand between
    /// the heading in the file and the definition, or the server keeps the
    /// heading as part of it. Nil when the user may not read the definition or it is encrypted.
    static func createModule(_ object: Object) -> [String]? {
        guard let definition = object.definition else { return nil }
        let off = [(object.usesQuotedIdentifier, "QUOTED_IDENTIFIER"), (object.usesANSINulls, "ANSI_NULLS")].filter { !$0.0 }.map(\.1)
        return ["SET ANSI_NULLS, QUOTED_IDENTIFIER ON"] + off.map { "SET \($0) OFF" } + [definition] + off.map { "SET \($0) ON" }
    }

    // MARK: - Rows

    static func rows(of table: Object, columns: [Column]) -> SchemaDump.Rows? {
        let written = columns.filter { !$0.isGenerated }
        guard !written.isEmpty else { return nil }
        let list = written.map { column in
            let name = quoted(column.name)
            return converted(name, column.baseType).map { "\($0) AS \(name)" } ?? name
        }
        return SchemaDump.Rows(
            name: table.name, table: TableRef(database: table.schema, name: table.name),
            query: "SELECT \(list.joined(separator: ", ")) FROM \(name(of: table))", rules: insertRules(columns)
        )
    }

    /// Types whose text the driver makes itself, shortens, or hands on as their
    /// bytes on the wire, read in a form that the server converts back
    /// without a loss: style 126 is ISO 8601, which does not depend on the
    /// session's language, and 23 the date alone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/cast-and-convert-transact-sql#date-and-time-styles).
    private static func converted(_ column: String, _ type: String) -> String? {
        switch type {
        case "date": "CONVERT(varchar(10), \(column), 23)"
        case "time", "datetime", "smalldatetime", "datetime2", "datetimeoffset": "CONVERT(varchar(40), \(column), 126)"
        case "money", "smallmoney": "CONVERT(decimal(19, 4), \(column))"
        case "uniqueidentifier": "CONVERT(varchar(36), \(column))"
        case "xml": "CONVERT(nvarchar(max), \(column))"
        case "sql_variant": "CONVERT(nvarchar(4000), \(column))"
        case "hierarchyid", "geography", "geometry": "CONVERT(varbinary(max), \(column))"
        default: nil
        }
    }

    static func insertRules(_ columns: [Column]) -> TableInsertRules {
        let identity = columns.first { $0.identity != nil }
        return TableInsertRules(
            generatedColumns: Set(columns.filter(\.isGenerated).map(\.name)),
            identity: identity == nil ? .ordinary : .identityInsert, identityColumn: identity?.name
        )
    }
}

// MARK: - The whole dump

/// Puts the statements of a catalog in an order in which each finds what it
/// needs: schemas, types, sequences, synonyms, the functions a column needs
/// and tables; the rows; then indexes, constraints, the other functions,
/// views, procedures and triggers.
struct SQLServerDumpBuilder {
    private let catalog: SQLServerCatalog
    private let objects: [Int64: SQLServerCatalog.Object]
    private let columns: [Int64: [SQLServerCatalog.Column]]
    private let needs: [String: Set<String>]
    private let needsFirst: [String: Set<String>]
    private var dump = SchemaDump()

    /// The settings a filtered index, an indexed view and an index on a
    /// computed column need. The session that runs the file can have them
    /// off, as one of sqlcmd has QUOTED_IDENTIFIER
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql#required-set-options-for-filtered-indexes).
    /// They stay on, as after a script of SQL Server's own tools: every
    /// other client has them on, and a session cannot be asked to put an
    /// unknown value back.
    static let opening = "SET ANSI_NULLS, ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL, QUOTED_IDENTIFIER ON"

    init(_ catalog: SQLServerCatalog) {
        self.catalog = catalog
        objects = Dictionary(catalog.objects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        columns = Dictionary(grouping: catalog.columns, by: \.object)
        // What a column of a table type needs, the type needs.
        let tableTypes = Dictionary(
            catalog.types.compactMap { type in type.table.map { ("o\($0)", "t\(type.id)") } }, uniquingKeysWith: { first, _ in first }
        )
        var needs: [String: Set<String>] = [:], needsFirst: [String: Set<String>] = [:]
        for dependency in catalog.dependencies {
            let object = tableTypes[dependency.object] ?? dependency.object
            guard object != dependency.needed else { continue }
            needs[object, default: []].insert(dependency.needed)
            if dependency.isForCreation { needsFirst[object, default: []].insert(dependency.needed) }
        }
        self.needs = needs
        self.needsFirst = needsFirst
    }

    mutating func build(of chosen: [SchemaObject], wholeDatabase: Bool, forBackup: Bool = true) -> SchemaDump {
        dump = SchemaDump()
        let selected: Set<String>
        if wholeDatabase {
            selected = Set(catalog.objects.map { "o\($0.id)" } + catalog.sequences.map { "o\($0.id)" }
                + catalog.synonyms.map { "o\($0.id)" } + catalog.types.map { "t\($0.id)" })
            dump.leftOut += catalog.others
        } else {
            selected = select(chosen)
        }
        dump.leftOut += catalog.missingParts.filter { selected.contains("o\($0.object)") }.map(\.leftOut)
        if forBackup || needsSettings(selected) { dump.opening = [Self.opening] }
        writeSchemas(selected, wholeDatabase: wholeDatabase)
        writeObjects(selected, wholeDatabase: wholeDatabase)
        return dump
    }

    /// What `opening` is for, and a module, which keeps the settings it was
    /// made under
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-quoted-identifier-transact-sql).
    private func needsSettings(_ selected: Set<String>) -> Bool {
        catalog.objects.contains { !$0.isTable && selected.contains("o\($0.id)") }
            || catalog.columns.contains { $0.computed != nil && selected.contains("o\($0.object)") }
            || catalog.indexes.contains { $0.filter != nil && selected.contains("o\($0.object)") }
    }

    /// The chosen objects and the types, sequences, synonyms and functions
    /// they need. A table, view or procedure they need and that was not
    /// chosen is named.
    private mutating func select(_ chosen: [SchemaObject]) -> Set<String> {
        var ids: [String: Int64] = [:]
        for object in catalog.objects { ids[TableRef(database: object.schema, name: object.name).spelledOut] = object.id }
        var selected = Set<String>()
        for object in chosen {
            if let id = ids[TableRef(database: object.database ?? "dbo", name: object.name).spelledOut] {
                selected.insert("o\(id)")
            } else {
                dump.leftOut.append(.init(kind: object.kind.rawValue, name: object.qualifiedName, reason: .notFound))
            }
        }
        for object in catalog.objects where object.isTrigger && selected.contains("o\(object.id)") {
            guard !selected.contains("o\(object.parent)"), let table = objects[object.parent] else { continue }
            dump.leftOut.append(.init(
                kind: Self.kind(table), name: "\(table.schema).\(table.name)", reason: .needs("\(object.schema).\(object.name)")
            ))
        }
        var pending = selected.sorted()
        while let object = pending.popLast() {
            for needed in (needs[object] ?? []).sorted() where !selected.contains(needed) {
                if let other = catalogObject(needed), Self.comesOnlyWhenChosen(other) {
                    dump.leftOut.append(.init(
                        kind: Self.kind(other), name: "\(other.schema).\(other.name)", reason: .needs(label(of: object))
                    ))
                } else {
                    selected.insert(needed)
                    pending.append(needed)
                }
            }
        }
        return selected
    }

    /// Nil for a type, which is no object.
    private func catalogObject(_ id: String) -> SQLServerCatalog.Object? {
        guard id.hasPrefix("o"), let number = Int64(id.dropFirst()) else { return nil }
        return objects[number]
    }

    /// Everything else, such as a function or a sequence, comes along with
    /// what needs it.
    private static func comesOnlyWhenChosen(_ object: SQLServerCatalog.Object) -> Bool {
        if object.isTable { return true }
        return object.isView ? true : object.type == "P"
    }

    private static func kind(_ object: SQLServerCatalog.Object) -> String {
        switch object.type {
        case "U": "table"
        case "V": "view"
        case "P": "procedure"
        case "TR": "trigger"
        default: "function"
        }
    }

    private func label(of id: String) -> String {
        guard let number = Int64(id.dropFirst()) else { return id }
        if id.hasPrefix("t") { return catalog.types.first { $0.id == number }.map { "\($0.schema).\($0.name)" } ?? id }
        return objects[number].map { "\($0.schema).\($0.name)" } ?? id
    }

    private mutating func writeSchemas(_ selected: Set<String>, wholeDatabase: Bool) {
        let dialect = SQLServerDialect()
        var schemas = Set(catalog.objects.filter { selected.contains("o\($0.id)") }.map(\.schema))
        schemas.formUnion(catalog.sequences.filter { selected.contains("o\($0.id)") }.map(\.schema))
        schemas.formUnion(catalog.synonyms.filter { selected.contains("o\($0.id)") }.map(\.schema))
        schemas.formUnion(catalog.types.filter { selected.contains("t\($0.id)") }.map(\.schema))
        if wholeDatabase { schemas.formUnion(catalog.schemas) }
        // CREATE SCHEMA has to be the only statement of its batch
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-schema-transact-sql).
        for schema in schemas.sorted() where schema != "dbo" {
            dump.beforeRows.append(.init(kind: "SCHEMA", name: schema, statements: [
                "IF SCHEMA_ID(\(dialect.stringLiteral(schema))) IS NULL "
                    + "EXEC(\(dialect.stringLiteral("CREATE SCHEMA \(dialect.quoteIdentifier(schema))")))",
            ]))
        }
    }

    private mutating func writeObjects(_ selected: Set<String>, wholeDatabase: Bool) {
        let types = catalog.types.filter { selected.contains("t\($0.id)") }
        let sequences = catalog.sequences.filter { selected.contains("o\($0.id)") }
        let synonyms = catalog.synonyms.filter { selected.contains("o\($0.id)") }
        // A table comes after the ones its foreign keys name, for a person who
        // reads the file, and for a file with rows only, whose tables have
        // their keys.
        let referenced = Dictionary(grouping: catalog.foreignKeys, by: \.object).mapValues { Set($0.map(\.referenced)) }
        let tables = DependencyOrder.sorted(
            catalog.objects.filter { $0.isTable && selected.contains("o\($0.id)") }, by: \.id, needs: referenced
        )
        let modules = catalog.objects.filter { !$0.isTable && !$0.isTrigger && selected.contains("o\($0.id)") }
        let triggers = catalog.objects.filter { $0.isTrigger && selected.contains("o\($0.id)") }

        var entries: [String: SchemaDump.Entry] = [:]
        for type in types {
            entries["t\(type.id)"] = catalog.createStatement(of: type).map { .init(kind: "TYPE", name: type.name, statements: [$0]) }
        }
        for sequence in sequences {
            entries["o\(sequence.id)"] = .init(
                kind: "SEQUENCE", name: sequence.name, statements: [SQLServerCatalog.createSequence(sequence)]
            )
        }
        for synonym in synonyms {
            entries["o\(synonym.id)"] = .init(kind: "SYNONYM", name: synonym.name, statements: [
                "CREATE SYNONYM \(SQLServerCatalog.qualified(synonym.schema, synonym.name)) FOR \(synonym.target)",
            ])
        }
        var parts: [Int64: TableDDLParts] = [:]
        for table in tables {
            let made = catalog.parts(of: table)
            parts[table.id] = made
            entries["o\(table.id)"] = .init(kind: "TABLE", name: table.name, statements: [made.create])
        }
        for module in modules {
            entries["o\(module.id)"] = entry(for: module)
        }

        let base = types.map { "t\($0.id)" } + sequences.map { "o\($0.id)" } + synonyms.map { "o\($0.id)" } + tables.map { "o\($0.id)" }
        let ordered = DependencyOrder.sorted(base + modules.map { "o\($0.id)" }, needs: needsFirst)
        let forTables = DependencyOrder.closure(of: base, needs: needsFirst)
        dump.beforeRows += ordered.filter(forTables.contains).compactMap { entries[$0] }
        writeRows(tables)

        // A check can call a function that no column needs.
        let forChecks = DependencyOrder.closure(of: base, needs: needs).subtracting(forTables)
        dump.afterRows += ordered.filter(forChecks.contains).compactMap { entries[$0] }
        func write(_ kind: String, _ list: KeyPath<TableDDLParts, [String]>) {
            for table in tables {
                guard let statements = parts[table.id]?[keyPath: list], !statements.isEmpty else { continue }
                dump.afterRows.append(.init(kind: kind, name: table.name, statements: statements))
            }
        }
        write("INDEXES", \.indexes)
        write("CONSTRAINTS", \.constraints)
        write("FOREIGN KEYS", \.foreignKeys)
        dump.afterRows += ordered.filter { !forTables.contains($0) && !forChecks.contains($0) }.compactMap { entries[$0] }
        for trigger in triggers {
            guard var made = entry(for: trigger), let table = objects[trigger.parent] else { continue }
            if trigger.isDisabled {
                made = .init(kind: made.kind, name: made.name, statements: made.statements + [
                    "DISABLE TRIGGER \(SQLServerCatalog.name(of: trigger)) ON \(SQLServerCatalog.name(of: table))",
                ])
            }
            dump.afterRows.append(made)
        }
        write("SETTINGS", \.details)
        writeProperties(selected, tables: Set(tables.map(\.id)), wholeDatabase: wholeDatabase)
        dump.sequences = sequences.map { TableRef(database: $0.schema, name: $0.name) }
    }

    /// A view with the indexes on it, whose clustered one is made first.
    private mutating func entry(for module: SQLServerCatalog.Object) -> SchemaDump.Entry? {
        let kind = Self.kind(module)
        guard var statements = SQLServerCatalog.createModule(module) else {
            dump.leftOut.append(.init(kind: kind, name: "\(module.schema).\(module.name)", reason: .notFound))
            return nil
        }
        if module.isView {
            let indexes = catalog.indexes.filter { $0.object == module.id }
            statements += (indexes.filter { $0.type == 1 } + indexes.filter { $0.type != 1 })
                .flatMap { SQLServerCatalog.createIndex($0, on: module) }
        }
        return .init(kind: kind.uppercased(), name: module.name, statements: statements)
    }

    private mutating func writeRows(_ tables: [SQLServerCatalog.Object]) {
        for table in tables {
            if let rows = SQLServerCatalog.rows(of: table, columns: columns[table.id] ?? []) { dump.rows.append(rows) }
        }
    }

    private mutating func writeProperties(_ selected: Set<String>, tables: Set<Int64>, wholeDatabase: Bool) {
        let statements = catalog.properties.filter { property in
            if let object = property.object { return selected.contains("o\(object)") && !tables.contains(object) }
            if let type = property.type { return selected.contains("t\(type)") }
            return wholeDatabase
        }.map(SQLServerCatalog.add)
        if !statements.isEmpty { dump.afterRows.append(.init(kind: "PROPERTIES", name: "", statements: statements)) }
    }
}

// MARK: - SchemaDumping

extension SQLServerIntrospector: SchemaDumping {
    /// A view or procedure can be one that is made with two of them off
    /// (`SQLServerCatalog.createModule`), so a restore that stops there turns
    /// them on again.
    public var restoreSettings: SchemaDump.SessionSettings? {
        .init(saving: SQLServerDumpBuilder.opening, puttingBack: [SQLServerDumpBuilder.opening])
    }

    public func schemaDump(of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool) async throws -> SchemaDump {
        let catalog = try await SQLServerCatalogReader(connection: connection, database: database)
            .everything(withOthers: wholeDatabase)
        var builder = SQLServerDumpBuilder(catalog)
        return builder.build(of: objects, wholeDatabase: wholeDatabase, forBackup: forBackup)
    }

    public func insertRules(for table: TableRef) async throws -> TableInsertRules {
        SQLServerCatalog.insertRules(try await self.table(table).catalog.columns)
    }

    /// `objectName`, so that a name with a dot finds its object.
    func table(_ ref: TableRef) async throws -> (catalog: SQLServerCatalog, object: SQLServerCatalog.Object) {
        let name = objectName(schema: ref.database ?? "dbo", name: ref.name)
        guard let id = try await connection.readCatalog("SELECT OBJECT_ID(\(name))", in: database).first?.integer(0) else {
            throw DriverError.queryFailed(message: "Cannot fetch definition for \(ref.name)", code: nil)
        }
        let catalog = try await SQLServerCatalogReader(connection: connection, database: database, objects: [id]).table()
        guard let object = catalog.objects.first else {
            throw DriverError.queryFailed(message: "Cannot fetch definition for \(ref.name)", code: nil)
        }
        return (catalog, object)
    }

    /// The next value of a table without rows is the one RESEED names, and
    /// that value plus the increment once it has rows
    /// (https://learn.microsoft.com/en-us/sql/t-sql/database-console-commands/dbcc-checkident-transact-sql).
    /// A table that was reseeded and has had no row since keeps no last value
    /// (seen on SQL Server 2022); IDENT_CURRENT is then the next one.
    public func positions(of dump: SchemaDump, emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry] {
        let dialect = SQLServerDialect()
        var entries: [SchemaDump.Entry] = []
        let identities = try await connection.readCatalog(
            """
            SELECT v.schema_name, v.name, CONVERT(varchar(40), ISNULL(v.last, v.now)), CONVERT(varchar(40), ISNULL(v.last + v.step, v.now))
            FROM (
                SELECT SCHEMA_NAME(o.schema_id) AS schema_name, o.name, CONVERT(decimal(38, 0), i.last_value) AS last,
                       CONVERT(decimal(38, 0), i.increment_value) AS step, CONVERT(decimal(38, 0), i.seed_value) AS seed,
                       IDENT_CURRENT(QUOTENAME(SCHEMA_NAME(o.schema_id)) + '.' + QUOTENAME(o.name)) AS now
                FROM sys.identity_columns i JOIN sys.tables o ON o.object_id = i.object_id
            ) v
            WHERE v.last IS NOT NULL OR v.now <> v.seed
            """,
            in: database
        )
        var next: [TableRef: (last: String, following: String)] = [:]
        for row in identities {
            guard let schema = row.text(0), let name = row.text(1), let last = row.text(2), let following = row.text(3) else { continue }
            next[TableRef(database: schema, name: name)] = (last, following)
        }
        for rows in dump.rows {
            guard let value = next[rows.table] else { continue }
            let name = dialect.stringLiteral(dialect.qualifiedName(of: rows.table))
            entries.append(.init(kind: "IDENTITY", name: rows.name, statements: [
                "DBCC CHECKIDENT (\(name), RESEED, \(emptyTables.contains(rows.table) ? value.following : value.last)) WITH NO_INFOMSGS",
            ]))
        }
        guard !dump.sequences.isEmpty else { return entries }

        // Before SQL Server 2017 nothing says whether the current value was
        // handed out, so one number may be skipped there, but none comes
        // twice.
        let unused = try await connection.readCatalog(
            "SELECT CASE WHEN COL_LENGTH('sys.sequences', 'last_used_value') IS NULL THEN 0 ELSE 1 END", in: database
        ).first?.integer(0) == 1 ? "q.last_used_value IS NULL" : "1 = 0"
        let sequences = try await connection.readCatalog(
            """
            SELECT SCHEMA_NAME(q.schema_id), q.name,
                   CONVERT(varchar(40), CASE
                       WHEN \(unused) THEN v.now
                       WHEN v.now + v.step BETWEEN v.low AND v.high THEN v.now + v.step
                       WHEN q.is_cycling = 0 THEN v.now
                       WHEN v.step > 0 THEN v.low ELSE v.high END),
                   CASE WHEN \(unused) OR q.is_cycling = 1 OR v.now + v.step BETWEEN v.low AND v.high THEN 0 ELSE 1 END
            FROM sys.sequences q CROSS APPLY (
                SELECT CONVERT(decimal(38, 0), q.current_value) AS now, CONVERT(decimal(38, 0), q.increment) AS step,
                       CONVERT(decimal(38, 0), q.minimum_value) AS low, CONVERT(decimal(38, 0), q.maximum_value) AS high
            ) v
            """,
            in: database
        )
        let chosen = Set(dump.sequences)
        for row in sequences {
            guard let schema = row.text(0), let name = row.text(1), let value = row.text(2) else { continue }
            let ref = TableRef(database: schema, name: name)
            guard chosen.contains(ref) else { continue }
            let sequence = dialect.qualifiedName(of: ref)
            // One that has handed out its last value hands it out once here,
            // so that it is used up again.
            entries.append(.init(kind: "SEQUENCE POSITION", name: name, statements: [
                "ALTER SEQUENCE \(sequence) RESTART WITH \(value)",
            ] + (row.integer(2) == 1 ? ["SELECT NEXT VALUE FOR \(sequence)"] : [])))
        }
        return entries
    }
}
