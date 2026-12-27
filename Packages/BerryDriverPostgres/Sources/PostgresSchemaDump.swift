import BerryDriverKit
import Foundation

// MARK: - The statements of one table

extension PostgresCatalog {
    private static let dialect = PostgresDialect()

    private static func quoted(_ name: String) -> String { dialect.quoteIdentifier(name) }
    static func qualified(_ schema: String, _ name: String) -> String { "\(quoted(schema)).\(quoted(name))" }
    static func name(of relation: Relation) -> String { qualified(relation.schema, relation.name) }

    /// The table in pieces. A foreign key that `isInherited` accepts comes
    /// with the table's parent and is left out, as is a check.
    func parts(of table: Relation, isInherited: (Constraint) -> Bool = { _ in false }) -> TableDDLParts {
        let own = constraints.filter { $0.relation == table.oid }
        let kept = own.filter { ["p", "u", "x"].contains($0.type) ? true : !isInherited($0) }
        let owned = sequences.filter { $0.owner == table.oid && !$0.isIdentity }
        return TableDDLParts(
            sequences: owned.map(Self.createSequence),
            create: createTable(table, constraints: []),
            indexes: indexes.filter { $0.relation == table.oid && !$0.isOfConstraint && $0.isValid }.map(\.definition),
            constraints: Self.inOrder(kept).filter { $0.type != "f" }.map { Self.add($0, to: table) },
            foreignKeys: kept.filter { $0.type == "f" }.map { Self.add($0, to: table) },
            details: details(of: table, owned: owned)
        )
    }

    /// The whole table as one text to read, with the constraints inside
    /// CREATE TABLE where PostgreSQL takes them.
    func text(of table: Relation) -> String {
        let own = Self.inOrder(constraints.filter { $0.relation == table.oid })
        // A constraint that existing rows were not checked for can only be
        // added to a table that is there
        // (https://www.postgresql.org/docs/current/sql-altertable.html#SQL-ALTERTABLE-DESC-ADD-TABLE-CONSTRAINT).
        let inside = own.filter { !$0.definition.hasSuffix(" NOT VALID") }
        var parts = self.parts(of: table)
        parts.create = createTable(table, constraints: inside)
        parts.constraints = []
        parts.foreignKeys = own.filter { $0.definition.hasSuffix(" NOT VALID") }.map { Self.add($0, to: table) }
        let comments = comments.compactMap(Self.comment)
        return (parts.statements + comments).map(Self.terminated).joined(separator: "\n\n")
    }

    private static func terminated(_ sql: String) -> String {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(";") ? trimmed : trimmed + ";"
    }

    private static func inOrder(_ constraints: [Constraint]) -> [Constraint] {
        let order = ["p", "u", "x", "c", "f"]
        return order.flatMap { type in constraints.filter { $0.type == type } }
    }

    private static func add(_ constraint: Constraint, to table: Relation) -> String {
        // A key of a partitioned table is made on each partition by a
        // statement of its own and attached; without ONLY it would be made
        // there twice.
        let isIndexed = constraint.type != "c" && constraint.type != "f"
        return "ALTER TABLE \(isIndexed ? "ONLY " : "")\(name(of: table)) "
            + "ADD CONSTRAINT \(quoted(constraint.name)) \(constraint.definition)"
    }

    private func createTable(_ table: Relation, constraints: [Constraint]) -> String {
        let lines = columns.filter { $0.relation == table.oid }.map { "    " + definition(of: $0, in: table) }
            + constraints.map { "    CONSTRAINT \(Self.quoted($0.name)) \($0.definition)" }
        var sql = "CREATE \(table.isUnlogged ? "UNLOGGED " : "")TABLE \(Self.name(of: table)) (\n\(lines.joined(separator: ",\n"))\n)"
        if let key = table.partitionKey { sql += "\nPARTITION BY \(key)" }
        return sql + Self.with(table.options)
    }

    private static func with(_ options: [String]) -> String {
        guard !options.isEmpty else { return "" }
        let list = options.map { option in
            let parts = option.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return option }
            return "\(parts[0]) = \(dialect.stringLiteral(parts[1]))"
        }
        return "\nWITH (\(list.joined(separator: ", ")))"
    }

    private func definition(of column: Column, in table: Relation) -> String {
        var sql = "\(Self.quoted(column.name)) \(column.type)"
        if let collation = column.collation { sql += " COLLATE \(collation)" }
        if column.isNotNull, column.notNullIsValid {
            if let name = column.notNullName { sql += " CONSTRAINT \(Self.quoted(name))" }
            sql += " NOT NULL"
            if column.notNullIsNotInherited { sql += " NO INHERIT" }
        }
        if !column.identity.isEmpty {
            // From PostgreSQL 17 on a partition has the identity of its
            // table, and one of its own keeps it from being attached
            // (https://www.postgresql.org/docs/17/ddl-identity-columns.html).
            if table.partitionBound == nil { sql += identity(of: column, in: table) }
        } else if let expression = column.expression {
            switch column.generated {
            case "": sql += " DEFAULT \(expression)"
            case "v": sql += " GENERATED ALWAYS AS (\(expression)) VIRTUAL"
            default: sql += " GENERATED ALWAYS AS (\(expression)) STORED"
            }
        }
        return sql
    }

    private func identity(of column: Column, in table: Relation) -> String {
        let clause = " GENERATED \(column.identity == "a" ? "ALWAYS" : "BY DEFAULT") AS IDENTITY"
        guard let sequence = sequences.first(where: {
            $0.isIdentity && $0.owner == table.oid && $0.ownerColumn == column.number
        }) else { return clause }
        var options = Self.optionsNotDefault(of: sequence)
        // The name PostgreSQL gives the sequence of a column.
        if sequence.schema != table.schema || sequence.name != "\(table.name)_\(column.name)_seq" {
            options.insert("SEQUENCE NAME \(Self.qualified(sequence.schema, sequence.name))", at: 0)
        }
        return options.isEmpty ? clause : "\(clause) (\(options.joined(separator: " ")))"
    }

    /// https://www.postgresql.org/docs/current/sql-createsequence.html
    private static func optionsNotDefault(of sequence: Sequence) -> [String] {
        let limits: (Int64, Int64) = switch sequence.type {
        case "smallint": (Int64(Int16.min), Int64(Int16.max))
        case "integer": (Int64(Int32.min), Int64(Int32.max))
        default: (.min, .max)
        }
        let ascends = sequence.increment > 0
        let minimum = ascends ? 1 : limits.0, maximum = ascends ? limits.1 : -1
        var options: [String] = []
        if sequence.increment != 1 { options.append("INCREMENT BY \(sequence.increment)") }
        if sequence.minimum != minimum { options.append("MINVALUE \(sequence.minimum)") }
        if sequence.maximum != maximum { options.append("MAXVALUE \(sequence.maximum)") }
        if sequence.start != (ascends ? sequence.minimum : sequence.maximum) { options.append("START WITH \(sequence.start)") }
        if sequence.cache != 1 { options.append("CACHE \(sequence.cache)") }
        if sequence.cycles { options.append("CYCLE") }
        return options
    }

    static func createSequence(_ sequence: Sequence) -> String {
        let type = sequence.type == "bigint" ? [] : ["AS \(sequence.type)"]
        return (["CREATE \(sequence.isUnlogged ? "UNLOGGED " : "")SEQUENCE \(qualified(sequence.schema, sequence.name))"]
            + type + optionsNotDefault(of: sequence)).joined(separator: " ")
    }

    /// Settings that need the columns and the indexes to be there.
    private func details(of table: Relation, owned: [Sequence]) -> [String] {
        let alter = "ALTER TABLE ONLY \(Self.name(of: table))"
        var details: [String] = []
        for sequence in owned {
            guard let column = columns.first(where: { $0.relation == table.oid && $0.number == sequence.ownerColumn }) else { continue }
            details.append(
                "ALTER SEQUENCE \(Self.qualified(sequence.schema, sequence.name)) "
                    + "OWNED BY \(Self.name(of: table)).\(Self.quoted(column.name))"
            )
        }
        for column in columns where column.relation == table.oid && column.isNotNull && !column.notNullIsValid {
            let name = Self.quoted(column.notNullName ?? "\(table.name)_\(column.name)_not_null")
            details.append("\(alter) ADD CONSTRAINT \(name) NOT NULL \(Self.quoted(column.name)) NOT VALID")
        }
        for index in indexes where index.relation == table.oid && index.isValid {
            if index.isClustered { details.append("\(alter) CLUSTER ON \(Self.quoted(index.name))") }
            if index.isReplicaIdentity { details.append("\(alter) REPLICA IDENTITY USING INDEX \(Self.quoted(index.name))") }
        }
        switch table.replicaIdentity {
        case "f": details.append("\(alter) REPLICA IDENTITY FULL")
        case "n": details.append("\(alter) REPLICA IDENTITY NOTHING")
        default: break
        }
        details += tableStatements.filter { $0.relation == table.oid }.map(\.sql)
        if table.hasRowSecurity { details.append("ALTER TABLE \(Self.name(of: table)) ENABLE ROW LEVEL SECURITY") }
        if table.forcesRowSecurity { details.append("\(alter) FORCE ROW LEVEL SECURITY") }
        return details
    }

    /// Nil for an object the identity of `pg_identify_object` does not name
    /// the way COMMENT ON does.
    static func comment(_ comment: Comment) -> String? {
        let target: String
        switch comment.type {
        case "table", "view", "materialized view", "index", "sequence", "type", "function", "procedure", "schema", "trigger", "rule",
             "policy":
            target = "\(comment.type.uppercased()) \(comment.identity)"
        case "table column", "view column", "materialized view column", "composite type column":
            target = "COLUMN \(comment.identity)"
        case "composite type": target = "TYPE \(comment.identity)"
        case "domain": target = "DOMAIN \(comment.identity)"
        case "table constraint": target = "CONSTRAINT \(comment.identity)"
        case "domain constraint":
            guard let separator = comment.identity.range(of: " on ", options: .backwards) else { return nil }
            target = "CONSTRAINT \(comment.identity.replacingCharacters(in: separator, with: " ON DOMAIN "))"
        case "statistics object": target = "STATISTICS \(comment.identity)"
        default: return nil
        }
        return "COMMENT ON \(target) IS \(dialect.stringLiteral(comment.text))"
    }

    // MARK: - Other objects

    /// Nil for a type this app has no statement for.
    func createStatement(of type: UserType) -> String? {
        let name = Self.qualified(type.schema, type.name)
        switch type.kind {
        case "e": return "CREATE TYPE \(name) AS ENUM (\(type.labels ?? ""))"
        case "c":
            let attributes = columns.filter { $0.relation == type.relation }.map { column in
                "    \(Self.quoted(column.name)) \(column.type)" + (column.collation.map { " COLLATE \($0)" } ?? "")
            }
            return "CREATE TYPE \(name) AS (\n\(attributes.joined(separator: ",\n"))\n)"
        case "d":
            guard let base = type.base else { return nil }
            var sql = "CREATE DOMAIN \(name) AS \(base)"
            if let collation = type.collation { sql += " COLLATE \(collation)" }
            if let value = type.defaultValue { sql += " DEFAULT \(value)" }
            if type.isNotNull { sql += " NOT NULL" }
            for check in constraints where check.domain == type.oid && !check.definition.hasSuffix(" NOT VALID") {
                sql += "\n    CONSTRAINT \(Self.quoted(check.name)) \(check.definition)"
            }
            let added = constraints.filter { $0.domain == type.oid && $0.definition.hasSuffix(" NOT VALID") }.map {
                ";\nALTER DOMAIN \(name) ADD CONSTRAINT \(Self.quoted($0.name)) \($0.definition)"
            }
            return sql + added.joined()
        case "r" where !type.hasCanonicalFunction:
            return "CREATE TYPE \(name) AS RANGE (\(type.rangeOptions.joined(separator: ", ")))"
        default: return nil
        }
    }

    /// CREATE MATERIALIZED VIEW fills the view itself, so one written after
    /// the rows needs no REFRESH
    /// (https://www.postgresql.org/docs/current/sql-creatematerializedview.html).
    static func createView(_ view: Relation) -> String {
        var definition = (view.viewDefinition ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if definition.hasSuffix(";") { definition.removeLast() }
        let isMaterialized = view.kind == "m"
        return "CREATE \(isMaterialized ? "MATERIALIZED " : "")VIEW \(name(of: view))\(with(view.options)) AS\n\(definition)"
            + (isMaterialized && !view.isPopulated ? "\nWITH NO DATA" : "")
    }

    /// A view can have a default for an INSERT through it.
    static func defaults(of view: Relation, columns: [Column]) -> [String] {
        columns.compactMap { column in
            column.expression.map { "ALTER VIEW \(name(of: view)) ALTER COLUMN \(quoted(column.name)) SET DEFAULT \($0)" }
        }
    }

    static func enabling(_ trigger: Trigger, on table: Relation) -> [String] {
        let action = switch trigger.enabled {
        case "D": "DISABLE TRIGGER"
        case "R": "ENABLE REPLICA TRIGGER"
        case "A": "ENABLE ALWAYS TRIGGER"
        default: ""
        }
        return action.isEmpty ? [] : ["ALTER TABLE \(name(of: table)) \(action) \(quoted(trigger.name))"]
    }

    // MARK: - Rows

    /// Oids of the types the driver decodes to a value whose literal gives
    /// the same value back, from PostgreSQL's
    /// `src/include/catalog/pg_type.dat`: boolean, bytea, the integers, text,
    /// json, float4, float8, bpchar, varchar, date, numeric, uuid, jsonb.
    private static let plainTypes: Set<Int64> = [
        16, 17, 20, 21, 23, 25, 114, 700, 701, 1042, 1043, 1082, 1700, 2950, 3802,
    ]

    /// Every other type is read as text, which the server reads back into
    /// the type: the driver hands on an enum, an array or an interval as its
    /// bytes, and a `Date` cannot hold the timestamp `infinity`.
    static func rows(of table: Relation, columns: [Column]) -> SchemaDump.Rows? {
        let written = columns.filter { $0.generated.isEmpty }
        guard !written.isEmpty else { return nil }
        let list = written.map { column in
            let name = quoted(column.name)
            return plainTypes.contains(column.baseType) ? name : "\(name)::text AS \(name)"
        }
        let ref = TableRef(database: table.schema, name: table.name)
        // ONLY: the rows of a child are written with the child.
        return SchemaDump.Rows(
            name: table.name, table: ref, query: "SELECT \(list.joined(separator: ", ")) FROM ONLY \(name(of: table))",
            rules: insertRules(columns)
        )
    }

    static func insertRules(_ columns: [Column]) -> TableInsertRules {
        let always = columns.first { $0.identity == "a" }
        return TableInsertRules(
            generatedColumns: Set(columns.filter { !$0.generated.isEmpty }.map(\.name)),
            identity: always == nil ? .ordinary : .overridingSystemValue, identityColumn: always?.name
        )
    }
}

// MARK: - The whole dump

/// Puts the statements of a catalog in an order in which each finds what it
/// needs, as `pg_dump` does
/// (https://www.postgresql.org/docs/current/app-pgdump.html): schemas,
/// extensions, then types, sequences, the functions a column needs and
/// tables, by their dependencies; the rows; then the other functions,
/// indexes, constraints, views, rules, policies, triggers and comments.
struct PostgresDumpBuilder {
    private let catalog: PostgresCatalog
    private let relations: [Int64: PostgresCatalog.Relation]
    private let columns: [Int64: [PostgresCatalog.Column]]
    private let typesByID: [Int64: PostgresCatalog.UserType]
    /// What each object needs, and what it needs to be created.
    private let needs: [String: Set<String>]
    private let needsFirst: [String: Set<String>]
    private let extensionsNeeded: [String: Set<Int64>]
    /// The object that stands for one the server keeps apart from it.
    private let aliases: [String: String]
    private var dump = SchemaDump()

    init(_ catalog: PostgresCatalog) {
        self.catalog = catalog
        relations = Dictionary(catalog.relations.map { ($0.oid, $0) }, uniquingKeysWith: { first, _ in first })
        columns = Dictionary(grouping: catalog.columns, by: \.relation)
        typesByID = Dictionary(catalog.types.map { ($0.oid, $0) }, uniquingKeysWith: { first, _ in first })

        let sequences = Set(catalog.sequences.map { "r\($0.oid)" })
        var aliases: [String: String] = [:]
        for type in catalog.types {
            // An array stands for its element, the row type of a table for
            // the table, and the relation of a composite type for the type.
            if let element = type.arrayOf { aliases["t\(type.oid)"] = "t\(element)" }
            if type.kind == "c" {
                if type.isOfTable { aliases["t\(type.oid)"] = "r\(type.relation)" }
                else { aliases["r\(type.relation)"] = "t\(type.oid)" }
            }
            if type.multirange != 0 { aliases["t\(type.multirange)"] = "t\(type.oid)" }
        }
        var needs: [String: Set<String>] = [:], needsFirst: [String: Set<String>] = [:]
        var extensionsNeeded: [String: Set<Int64>] = [:]
        for dependency in catalog.dependencies {
            let object = Self.resolved(dependency.object, aliases)
            if let id = dependency.extensionID { extensionsNeeded[object, default: []].insert(id) }
            guard let needed = dependency.needed.map({ Self.resolved($0, aliases) }) else { continue }
            // A sequence hangs on the column that owns it, and the column's
            // default needs the sequence.
            guard object != needed, !sequences.contains(object) else { continue }
            needs[object, default: []].insert(needed)
            if dependency.isForCreation { needsFirst[object, default: []].insert(needed) }
        }
        self.needs = needs
        self.needsFirst = needsFirst
        self.extensionsNeeded = extensionsNeeded
        self.aliases = aliases
    }

    private static func resolved(_ id: String, _ aliases: [String: String]) -> String {
        var id = id
        for _ in 0..<3 { id = aliases[id] ?? id }
        return id
    }

    mutating func build(of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool = true) -> SchemaDump {
        dump = SchemaDump()
        let triggers: [PostgresCatalog.Trigger]
        let selected: Set<String>
        let extensions: Set<Int64>
        if wholeDatabase {
            extensions = Set(catalog.extensions.map(\.oid))
            selected = Set(catalog.relations.map { "r\($0.oid)" } + catalog.sequences.map { "r\($0.oid)" }
                + catalog.types.map { "t\($0.oid)" } + catalog.routines.map { "f\($0.oid)" })
            triggers = catalog.triggers
            dump.leftOut += catalog.others
        } else {
            let members = Dictionary(
                catalog.members.map { (TableRef(database: $0.schema, name: $0.name).spelledOut, $0) }, uniquingKeysWith: { first, _ in first }
            )
            (selected, triggers) = select(objects, members: members)
            extensions = Set(selected.flatMap { extensionsNeeded[$0] ?? [] })
                .union(objects.compactMap { members[Self.key(of: $0)]?.extensionID })
        }
        writeSettings(all: forBackup, hasRoutines: catalog.routines.contains { selected.contains("f\($0.oid)") })
        writeSchemasAndExtensions(selected, extensions: extensions, wholeDatabase: wholeDatabase)
        writeObjects(selected, triggers: triggers)
        return dump
    }

    // MARK: Selection

    private static func key(of object: SchemaObject) -> String {
        TableRef(database: object.database ?? "public", name: object.name).spelledOut
    }

    /// The chosen objects, the partitions of a chosen table, and the types,
    /// sequences and functions all of them need. A member of an extension is
    /// no object to select: its extension is written. A chosen object that
    /// needs a table or a view that was not chosen is still written, since
    /// the database it is restored into may have that one.
    private mutating func select(
        _ objects: [SchemaObject], members: [String: PostgresCatalog.Member]
    ) -> (Set<String>, [PostgresCatalog.Trigger]) {
        var relationIDs: [String: Int64] = [:]
        for relation in catalog.relations { relationIDs[TableRef(database: relation.schema, name: relation.name).spelledOut] = relation.oid }
        var routineIDs: [String: Int64] = [:]
        for routine in catalog.routines { routineIDs[TableRef(database: routine.schema, name: routine.signature).spelledOut] = routine.oid }
        var chosen = Set<String>()
        var triggers: [PostgresCatalog.Trigger] = []
        for object in objects {
            let key = Self.key(of: object)
            if object.kind != .trigger, let member = members[key] {
                if let type = member.type { chosen.insert(Self.resolved("t\(type)", aliases)) }
                continue
            }
            switch object.kind {
            case .table, .view:
                if let oid = relationIDs[key] { chosen.insert("r\(oid)") } else { missing(object) }
            case .function, .procedure:
                if let oid = routineIDs[key] { chosen.insert("f\(oid)") } else { missing(object) }
            case .trigger:
                let found = catalog.triggers.filter { $0.name == object.name && relations[$0.relation]?.schema == object.database ?? "public" }
                if found.isEmpty { missing(object) }
                triggers += found
                let functions = Set(found.map(\.function))
                chosen.formUnion(catalog.routines.filter { functions.contains($0.oid) }.map { "f\($0.oid)" })
            case .index: missing(object)
            }
        }
        var partitions: [String: Set<String>] = [:]
        for relation in catalog.relations where relation.partitionBound != nil {
            for parent in relation.parents { partitions["r\(parent)", default: []].insert("r\(relation.oid)") }
        }
        chosen = DependencyOrder.closure(of: chosen, needs: partitions)
        for sequence in catalog.sequences {
            if let owner = sequence.owner, chosen.contains("r\(owner)") { chosen.insert("r\(sequence.oid)") }
        }

        var selected = chosen
        var pending = Array(chosen)
        while let object = pending.popLast() {
            for needed in needs[object] ?? [] where !selected.contains(needed) {
                if let oid = Self.relationID(needed), let relation = relations[oid] {
                    let kind = relation.isTable ? "table" : "view"
                    dump.leftOut.append(.init(
                        kind: kind, name: "\(relation.schema).\(relation.name)", reason: .needs(label(of: object))
                    ))
                } else {
                    selected.insert(needed)
                    pending.append(needed)
                }
            }
        }
        return (selected, triggers)
    }

    private mutating func missing(_ object: SchemaObject) {
        dump.leftOut.append(.init(kind: object.kind.rawValue, name: object.qualifiedName, reason: .notFound))
    }

    private static func relationID(_ id: String) -> Int64? {
        id.hasPrefix("r") ? Int64(id.dropFirst()) : nil
    }

    private func label(of id: String) -> String {
        guard let oid = Int64(id.dropFirst()) else { return id }
        if id.hasPrefix("t") { return typesByID[oid].map { "\($0.schema).\($0.name)" } ?? id }
        if id.hasPrefix("f") { return catalog.routines.first { $0.oid == oid }.map { "\($0.schema).\($0.signature)" } ?? id }
        return relations[oid].map { "\($0.schema).\($0.name)" }
            ?? catalog.sequences.first { $0.oid == oid }.map { "\($0.schema).\($0.name)" } ?? id
    }

    // MARK: Statements

    /// The definitions were printed under the reader's settings and must be
    /// read under the same. A function whose body names something that comes
    /// later is taken with `check_function_bodies` off
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-CHECK-FUNCTION-BODIES).
    /// What the session that restores had before is kept in settings of our
    /// own, whose names take a prefix
    /// (https://www.postgresql.org/docs/current/runtime-config-custom.html),
    /// since RESET goes back to the default of the user or the database.
    ///
    /// Without `all`, only those that the definitions need. The path is
    /// always one of them: a key and a default name their table and sequence
    /// without the schema when it is on the reader's path, and the first
    /// match on the path of the session that runs the file is taken
    /// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PATH).
    /// On PostgreSQL 16 a session with the path `tenant_a, public` attached
    /// `REFERENCES customers (id)` to `tenant_a.customers`, with no error.
    /// An ISO date and an interval in the style `postgres` are read alike
    /// under every setting
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html#DATATYPE-DATETIME-INPUT).
    private mutating func writeSettings(all: Bool, hasRoutines: Bool) {
        let dialect = PostgresDialect()
        let path = catalog.searchPath.isEmpty ? "\"\"" : catalog.searchPath.map(dialect.quoteIdentifier).joined(separator: ", ")
        let each: [(isNeeded: Bool, sql: String)] = [
            (true, "SELECT pg_catalog.set_config('search_path', \(dialect.stringLiteral(path)), false)"),
            (hasRoutines, "SET check_function_bodies = off"),
            (catalog.standardStrings != "on", "SET standard_conforming_strings = \(catalog.standardStrings)"),
            (!catalog.dateStyle.hasPrefix("ISO"), "SET datestyle = \(dialect.stringLiteral(catalog.dateStyle))"),
            (catalog.intervalStyle != "postgres", "SET intervalstyle = \(dialect.stringLiteral(catalog.intervalStyle))"),
        ]
        dump.opening = [Self.settings.saving] + each.filter { all || $0.isNeeded }.map(\.sql)
        dump.closing = Self.settings.puttingBack
    }

    /// Nothing is put back when nothing is kept, or no longer, as after a
    /// ROLLBACK of the transaction the restore ran in: a setting of our own
    /// is then empty, and so would the search path be.
    static let settings: SchemaDump.SessionSettings = {
        let changed = ["search_path", "check_function_bodies", "standard_conforming_strings", "datestyle", "intervalstyle"]
        return .init(
            saving: setAll(changed.map { ("berrydb.\($0)", $0) }),
            puttingBack: [
                setAll(changed.map { ($0, "berrydb.\($0)") })
                    + "\nWHERE pg_catalog.current_setting('berrydb.check_function_bodies', true) <> ''",
            ]
        )
    }()

    private static func setAll(_ settings: [(name: String, source: String)]) -> String {
        "SELECT " + settings.map {
            "pg_catalog.set_config('\($0.name)', pg_catalog.current_setting('\($0.source)'), false)"
        }.joined(separator: ",\n       ")
    }

    private mutating func writeSchemasAndExtensions(_ selected: Set<String>, extensions wanted: Set<Int64>, wholeDatabase: Bool) {
        let dialect = PostgresDialect()
        let extensions = catalog.extensions.filter { wanted.contains($0.oid) }
        var schemas = Set(extensions.map(\.schema))
        if wholeDatabase {
            schemas = schemas.union(catalog.schemas)
        } else {
            schemas = schemas.union(catalog.relations.filter { selected.contains("r\($0.oid)") }.map(\.schema))
            schemas = schemas.union(catalog.sequences.filter { selected.contains("r\($0.oid)") }.map(\.schema))
            schemas = schemas.union(catalog.types.filter { selected.contains("t\($0.oid)") }.map(\.schema))
            schemas = schemas.union(catalog.routines.filter { selected.contains("f\($0.oid)") }.map(\.schema))
        }
        // Every new database has `public`
        // (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PUBLIC),
        // and IF NOT EXISTS still needs the right to create one.
        for schema in schemas.sorted() where schema != "public" && !schema.hasPrefix("pg_") {
            dump.beforeRows.append(.init(
                kind: "SCHEMA", name: schema, statements: ["CREATE SCHEMA IF NOT EXISTS \(dialect.quoteIdentifier(schema))"]
            ))
        }
        for item in extensions {
            dump.beforeRows.append(.init(kind: "EXTENSION", name: item.name, statements: [
                "CREATE EXTENSION IF NOT EXISTS \(dialect.quoteIdentifier(item.name)) WITH SCHEMA \(dialect.quoteIdentifier(item.schema))",
            ]))
        }
    }

    private mutating func writeObjects(_ selected: Set<String>, triggers: [PostgresCatalog.Trigger]) {
        // The other types are made with the table, the type or the range
        // they belong to.
        let types = catalog.types.filter { type in
            guard type.arrayOf == nil, !type.isOfTable, type.kind != "m" else { return false }
            return selected.contains("t\(type.oid)")
        }
        let sequences = catalog.sequences.filter { selected.contains("r\($0.oid)") }
        let routines = catalog.routines.filter { selected.contains("f\($0.oid)") }
        // A table comes after the ones its foreign keys name, for a person who
        // reads the file, and for a file with rows only, whose tables have
        // their keys.
        var referenced: [Int64: Set<Int64>] = [:]
        for key in catalog.dependencies where !key.isForCreation {
            guard let table = Self.relationID(key.object), let other = key.needed.flatMap(Self.relationID) else { continue }
            referenced[table, default: []].insert(other)
        }
        let tables = DependencyOrder.sorted(
            catalog.relations.filter { $0.isTable && selected.contains("r\($0.oid)") }, by: \.oid, needs: referenced
        )
        let views = catalog.relations.filter { $0.isView && selected.contains("r\($0.oid)") }

        var entries: [String: SchemaDump.Entry] = [:]
        for type in types {
            entries["t\(type.oid)"] = entry(for: type)
        }
        for sequence in sequences where !sequence.isIdentity {
            entries["r\(sequence.oid)"] = .init(
                kind: "SEQUENCE", name: sequence.name, statements: [PostgresCatalog.createSequence(sequence)]
            )
        }
        for routine in routines {
            guard let definition = routine.definition else {
                dump.leftOut.append(.init(kind: "aggregate", name: "\(routine.schema).\(routine.signature)", reason: .notSupported))
                continue
            }
            entries["f\(routine.oid)"] = .init(
                kind: routine.kind == "p" ? "PROCEDURE" : "FUNCTION", name: routine.signature, statements: [definition]
            )
        }
        let chosenTables = Set(tables.map(\.oid))
        var parts: [Int64: TableDDLParts] = [:]
        for table in tables {
            parts[table.oid] = catalog.parts(of: table, isInherited: { chosenTables.contains($0.inheritedFrom) })
            entries["r\(table.oid)"] = .init(kind: "TABLE", name: table.name, statements: [parts[table.oid]?.create ?? ""])
        }
        let indexes = Dictionary(grouping: catalog.indexes, by: \.relation)
        for view in views {
            entries["r\(view.oid)"] = .init(
                kind: view.kind == "m" ? "MATERIALIZED VIEW" : "VIEW", name: view.name,
                statements: [PostgresCatalog.createView(view)] + PostgresCatalog.defaults(of: view, columns: columns[view.oid] ?? [])
                    + (indexes[view.oid] ?? []).filter(\.isValid).map(\.definition)
            )
        }

        let all = types.map { "t\($0.oid)" } + sequences.map { "r\($0.oid)" } + routines.map { "f\($0.oid)" }
            + tables.map { "r\($0.oid)" } + views.map { "r\($0.oid)" }
        let ordered = DependencyOrder.sorted(all, needs: needsFirst)
        let forTables = DependencyOrder.closure(
            of: types.map { "t\($0.oid)" } + sequences.map { "r\($0.oid)" } + tables.map { "r\($0.oid)" }, needs: needsFirst
        )
        dump.beforeRows += ordered.filter(forTables.contains).compactMap { entries[$0] }
        writeParents(tables, chosen: chosenTables)
        writeRows(tables)

        // A view can group by a primary key and select the other columns, so
        // the constraints come before the views; an index can call a
        // function, so the functions come before the indexes.
        let viewIDs = Set(views.map { "r\($0.oid)" })
        let later = ordered.filter { !forTables.contains($0) }
        func needsView(_ id: String) -> Bool {
            !DependencyOrder.closure(of: [id], needs: needsFirst).isDisjoint(with: viewIDs)
        }
        let withoutView = later.filter { !needsView($0) }
        dump.afterRows += withoutView.compactMap { entries[$0] }
        writeKeysAndIndexes(tables, parts: parts, indexes: indexes)
        let early = Set(withoutView)
        dump.afterRows += later.filter { !early.contains($0) }.compactMap { entries[$0] }
        writeDetails(tables, parts: parts)
        writeDetails(ofViews: views)
        writeTriggersAndComments(selected, triggers: triggers)
        dump.sequences = sequences.filter(\.isReadable).map { TableRef(database: $0.schema, name: $0.name) }
        dump.leftOut += sequences.filter { !$0.isReadable }.map {
            .init(kind: "position of the sequence", name: "\($0.schema).\($0.name)", reason: .unknownPosition)
        }
    }

    private mutating func entry(for type: PostgresCatalog.UserType) -> SchemaDump.Entry? {
        guard let sql = catalog.createStatement(of: type) else {
            dump.leftOut.append(.init(kind: "type", name: "\(type.schema).\(type.name)", reason: .notSupported))
            return nil
        }
        return .init(kind: "TYPE", name: type.name, statements: [sql])
    }

    /// Each child is created with all its columns and then joined to its
    /// parent, which keeps the order of its columns, as `pg_dump` does for
    /// partitions.
    private mutating func writeParents(_ tables: [PostgresCatalog.Relation], chosen: Set<Int64>) {
        for table in tables {
            for parent in table.parents.compactMap({ relations[$0] }) {
                let parentName = "\(parent.schema).\(parent.name)"
                guard chosen.contains(parent.oid) else {
                    dump.leftOut.append(.init(kind: "table", name: parentName, reason: .needs("\(table.schema).\(table.name)")))
                    continue
                }
                let sql = table.partitionBound.map {
                    "ALTER TABLE \(PostgresCatalog.name(of: parent)) ATTACH PARTITION \(PostgresCatalog.name(of: table)) \($0)"
                } ?? "ALTER TABLE \(PostgresCatalog.name(of: table)) INHERIT \(PostgresCatalog.name(of: parent))"
                dump.beforeRows.append(.init(
                    kind: table.partitionBound == nil ? "INHERITANCE" : "PARTITION", name: table.name, statements: [sql]
                ))
            }
        }
    }

    private mutating func writeRows(_ tables: [PostgresCatalog.Relation]) {
        for table in tables where table.kind == "r" {
            if table.hidesRows {
                dump.leftOut.append(.init(kind: "table", name: "\(table.schema).\(table.name)", reason: .hiddenRows))
            }
            if let rows = PostgresCatalog.rows(of: table, columns: columns[table.oid] ?? []) { dump.rows.append(rows) }
        }
    }

    private mutating func writeKeysAndIndexes(
        _ tables: [PostgresCatalog.Relation], parts: [Int64: TableDDLParts], indexes: [Int64: [PostgresCatalog.Index]]
    ) {
        func write(_ kind: String, _ list: KeyPath<TableDDLParts, [String]>) {
            for table in tables {
                guard let statements = parts[table.oid]?[keyPath: list], !statements.isEmpty else { continue }
                dump.afterRows.append(.init(kind: kind, name: table.name, statements: statements))
            }
        }
        write("INDEXES", \.indexes)
        write("CONSTRAINTS", \.constraints)
        let present = Dictionary(
            tables.flatMap { indexes[$0.oid] ?? [] }.map { ($0.oid, $0) }, uniquingKeysWith: { first, _ in first }
        )
        for index in present.values.sorted(by: { ($0.schema, $0.name) < ($1.schema, $1.name) }) {
            guard let parent = index.parent.flatMap({ present[$0] }) else { continue }
            dump.afterRows.append(.init(kind: "INDEX PARTITION", name: index.name, statements: [
                "ALTER INDEX \(PostgresCatalog.qualified(parent.schema, parent.name)) ATTACH PARTITION \(PostgresCatalog.qualified(index.schema, index.name))",
            ]))
        }
        for index in tables.flatMap({ indexes[$0.oid] ?? [] }) where !index.isValid {
            dump.leftOut.append(.init(kind: "invalid index", name: "\(index.schema).\(index.name)", reason: .notSupported))
        }
        write("FOREIGN KEYS", \.foreignKeys)
    }

    private mutating func writeDetails(_ tables: [PostgresCatalog.Relation], parts: [Int64: TableDDLParts]) {
        for table in tables {
            guard let details = parts[table.oid]?.details, !details.isEmpty else { continue }
            dump.afterRows.append(.init(kind: "SETTINGS", name: table.name, statements: details))
        }
    }

    /// The rules on a view, and the statistics and the clustered index of a
    /// materialized one.
    private mutating func writeDetails(ofViews views: [PostgresCatalog.Relation]) {
        for view in views {
            let clustered = catalog.indexes.filter { $0.relation == view.oid && $0.isClustered && $0.isValid }.map {
                "ALTER MATERIALIZED VIEW \(PostgresCatalog.name(of: view)) CLUSTER ON \(PostgresDialect().quoteIdentifier($0.name))"
            }
            let statements = clustered + catalog.tableStatements.filter { $0.relation == view.oid }.map(\.sql)
            if !statements.isEmpty { dump.afterRows.append(.init(kind: "SETTINGS", name: view.name, statements: statements)) }
        }
    }

    private mutating func writeTriggersAndComments(_ selected: Set<String>, triggers: [PostgresCatalog.Trigger]) {
        for trigger in triggers {
            guard let table = relations[trigger.relation] else {
                // One on a table of an extension comes with the extension.
                if trigger.isOnForeignTable {
                    dump.leftOut.append(.init(kind: "trigger on a foreign table", name: trigger.name, reason: .notSupported))
                }
                continue
            }
            if !selected.contains("r\(trigger.relation)") {
                dump.leftOut.append(.init(
                    kind: table.isTable ? "table" : "view", name: "\(table.schema).\(table.name)", reason: .needs(trigger.name)
                ))
            }
            dump.afterRows.append(.init(
                kind: "TRIGGER", name: trigger.name, statements: [trigger.definition] + PostgresCatalog.enabling(trigger, on: table)
            ))
        }
        let triggerIDs = Set(triggers.map(\.oid))
        // `pg_identify_object` quotes a name only where it has to be.
        let schemas = Set(dump.beforeRows.filter { $0.kind == "SCHEMA" }.flatMap {
            [$0.name, PostgresDialect().quoteIdentifier($0.name)]
        })
        let comments = catalog.comments.filter { comment in
            if let trigger = comment.trigger { return triggerIDs.contains(trigger) }
            if comment.type == "schema" { return schemas.contains(comment.identity) }
            return selected.contains(comment.owner) || selected.contains(typeOwner(comment.owner))
        }.compactMap(PostgresCatalog.comment)
        if !comments.isEmpty { dump.afterRows.append(.init(kind: "COMMENTS", name: "", statements: comments)) }
    }

    /// A comment on an attribute of a composite type hangs on its relation.
    private func typeOwner(_ owner: String) -> String {
        guard let oid = Self.relationID(owner), let type = catalog.types.first(where: { $0.relation == oid && !$0.isOfTable }) else {
            return owner
        }
        return "t\(type.oid)"
    }
}

// MARK: - SchemaDumping

extension PostgresIntrospector: SchemaDumping {
    public var restoreSettings: SchemaDump.SessionSettings? { PostgresDumpBuilder.settings }

    /// The catalog of one table or view.
    func table(_ ref: TableRef) async throws -> PostgresCatalog {
        guard let oid = try await PostgresCatalogReader.oid(of: ref, on: connection) else { return PostgresCatalog() }
        return try await PostgresCatalogReader(connection: connection, relations: [oid]).table()
    }

    public func schemaDump(of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool) async throws -> SchemaDump {
        let catalog = try await PostgresCatalogReader(connection: connection).database(withOthers: wholeDatabase)
        var builder = PostgresDumpBuilder(catalog)
        return builder.build(of: objects, wholeDatabase: wholeDatabase, forBackup: forBackup)
    }

    public func insertRules(for table: TableRef) async throws -> TableInsertRules {
        PostgresCatalog.insertRules(try await self.table(table).columns)
    }

    public func positions(of dump: SchemaDump, emptyTables: Set<TableRef>) async throws -> [SchemaDump.Entry] {
        let dialect = PostgresDialect()
        var entries: [SchemaDump.Entry] = []
        for sequence in dump.sequences {
            let name = dialect.qualifiedName(of: sequence)
            guard let row = try await connection.queryAll("SELECT last_value, is_called FROM \(name)").first,
                  let value = row.integer(0) else { continue }
            entries.append(.init(kind: "SEQUENCE POSITION", name: sequence.name, statements: [
                "SELECT pg_catalog.setval(\(dialect.stringLiteral(name)), \(value), \(row.flag(1)))",
            ]))
        }
        return entries
    }
}
