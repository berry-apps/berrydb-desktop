import BerryCore
import BerryDriverKit
import BerryStore

/// Texts of one side as they are written for the target. In them the name of
/// the schema of the source becomes that of the target, where both are
/// compared although they are called differently.
struct SchemaScriptSpelling: Sendable {
    let engine: SchemaSnapshot.Engine
    let dialect: any SQLDialect
    /// Finds where a text names the schema it is in. Nil for texts of the
    /// target, which stay as they are.
    let own: ComparableSpelling?
    /// The names in the target that take the place of those.
    let targetSchema: String?
    let targetDatabase: String?

    /// - Parameter own: the spelling of the source in the comparison. What is
    ///   ignored there is written all the same.
    init(engine: SchemaSnapshot.Engine, dialect: any SQLDialect, own: ComparableSpelling? = nil, schema: String? = nil, database: String? = nil) {
        self.engine = engine
        self.dialect = dialect
        targetSchema = schema
        targetDatabase = database
        guard let own else {
            self.own = nil
            return
        }
        var whole = ComparableSpelling(engine: own.engine, ignored: [], ownSchema: own.ownSchema)
        whole.ownObjects = own.ownObjects
        whole.ownDatabase = own.ownDatabase
        whole.objectsInNamesake = own.objectsInNamesake
        self.own = whole
    }

    func schema(_ name: String?) -> String? {
        guard engine != .sqlite else { return nil }
        guard let own = own?.ownSchema, let targetSchema, name == own else { return name }
        return targetSchema
    }

    func text(_ sql: String) -> String {
        guard let own, own.ownSchema != nil || own.ownDatabase != nil else { return sql }
        let words = own.spelled(sql, isQuery: true)
        let pieces = words.pieces.map { piece -> String in
            guard let reference = piece.reference else { return piece.space + piece.text }
            guard reference.rest.isEmpty else {
                // `'app.orders_id_seq'::regclass`
                // The rest has the quote that ends the text.
                let schema = dialect.quoteIdentifier(targetSchema ?? "")
                let name = (engine == .sqlserver ? SQLQuoting.transactSQL(schema) : SQLQuoting.quoted(schema, open: "'", close: "'")).dropLast()
                return piece.space + "\(name)." + reference.rest.dropFirst()
            }
            let isDatabase = own.ownDatabase.map { reference.name.hasPrefix("\($0).") && !isSchema(piece.text) } ?? false
            guard let name = isDatabase ? targetDatabase : targetSchema else { return piece.space + piece.text }
            return piece.space + dialect.quoteIdentifier(name)
        }
        return pieces.joined()
    }

    private func isSchema(_ text: String) -> Bool {
        let name = CatalogToken.all(in: text).first?.name ?? text
        return own?.ownSchema.map { $0.lowercased() == name.lowercased() } ?? false
    }

    // MARK: - Columns

    /// The own sequence of a `serial` column has the name the server gives it.
    /// Any other one would have to be there first.
    func sequence(of column: SchemaDefinition.Column, in table: String) -> (serial: String?, name: String)? {
        guard engine == .postgres, let value = column.defaultValue else { return nil }
        let tokens = CatalogToken.all(in: value)
        guard tokens.first?.isWord("nextval") == true, let text = tokens.first(where: { $0.kind == .string })?.name else { return nil }
        let name = CatalogToken.all(in: text).last { $0.kind != .symbol }?.name ?? text
        let types = ["smallint": "smallserial", "integer": "serial", "bigint": "bigserial"]
        let isOwn = name == "\(table)_\(column.name)_seq" && !column.nullable
        return (isOwn ? types[column.type] : nil, name)
    }

    /// A default as DEFAULT takes it. SQLite tells an expression without the
    /// parentheses it needs. Nil when that is not one expression.
    func written(default value: String) -> String? { engine == .sqlite ? SQLiteTableText.defaultText(value) : text(value) }

    /// Whether SQLite takes a default for a new column of a table with rows,
    /// in the words of `written(default:)`
    /// (https://www.sqlite.org/lang_altertable.html#altertabaddcol).
    static func isConstant(_ value: String) -> Bool {
        !value.hasPrefix("(") && !["CURRENT_TIME", "CURRENT_DATE", "CURRENT_TIMESTAMP"].contains(value.uppercased())
    }

    /// The column with everything in its type that a new one states there,
    /// but for NULL and the default. What is kept back of it is left out.
    func design(of column: SchemaDefinition.Column, in table: String, _ facts: TableRules.Column?) -> ColumnDesign {
        var type = text(column.type)
        var isNullable = column.nullable
        var value = column.givenDefault.map { written(default: $0) ?? $0 }
        if let serial = sequence(of: column, in: table)?.serial { (type, value) = (serial, nil) }
        if let collation = facts?.collation, engine != .sqlite || facts?.expression == nil { type += " COLLATE \(text(collation))" }
        if let expression = facts?.expression.map(text), !TableRules.isKeptBack(facts?.expression) {
            let isStored = facts?.generation == .stored
            value = nil
            switch engine {
            case .sqlserver:
                type = "AS \(expression)" + (isStored ? " PERSISTED" : "") + (isStored && !column.nullable ? " NOT NULL" : "")
                isNullable = true
            case .sqlite: type += " GENERATED ALWAYS AS \(expression)" + (isStored ? " STORED" : " VIRTUAL")
            case .postgres, .mysql, .mariadb: type += " GENERATED ALWAYS AS (\(expression))" + (isStored ? " STORED" : " VIRTUAL")
            }
        }
        if let identity = facts?.identity, engine != .sqlite { type += " \(identity)" }
        if engine.hasColumnComments {
            if let update = facts?.onUpdate { type += " ON UPDATE \(update)" }
            if facts?.isInvisible == true { type += " INVISIBLE" }
            if let comment = facts?.givenComment { type += " COMMENT \(dialect.plainQuotedString(comment))" }
        }
        return ColumnDesign(name: column.name, type: type, isNullable: isNullable, defaultValue: value)
    }

    // MARK: - Indexes and constraints

    /// Nil for a plain one, which the names of its columns describe.
    func wording(of index: TableRules.Index) -> IndexWording? {
        let method = index.method?.uppercased() ?? ""
        var kind: String?
        var definition = ""
        switch engine {
        case .postgres: if method != "BTREE", let method = index.method { definition = "USING \(method) " }
        case .mysql, .mariadb: if ["FULLTEXT", "SPATIAL"].contains(method) { kind = method }
        case .sqlserver: if method == "CLUSTERED" { kind = method }
        case .sqlite: break
        }
        let parts = index.parts.map { part -> String in
            let options = part.options.map { $0.hasPrefix("(") ? $0 : " \(text($0))" } ?? ""
            guard part.isExpression == true else { return dialect.quoteIdentifier(part.text) + options }
            let expression = text(part.text)
            return (engine == .sqlite ? expression : "(\(expression))") + options
        }
        definition += "(\(parts.joined(separator: ", ")))"
        if let included = index.included { definition += " INCLUDE (\(included.map(dialect.quoteIdentifier).joined(separator: ", ")))" }
        let properties = Self.written(index.properties)
        let filter = index.filter.map { " WHERE \(text($0))" } ?? ""
        if engine == .sqlserver {
            definition += filter + (properties.isEmpty ? "" : " WITH (\(properties.joined(separator: ", ")))")
        } else {
            definition += properties.map { " \($0)" }.joined() + filter
        }
        let plain = "(" + index.parts.map { dialect.quoteIdentifier($0.text) }.joined(separator: ", ") + ")"
        return kind == nil && definition == plain ? nil : IndexWording(kind: kind, definition: definition)
    }

    /// The properties of an index that CREATE INDEX takes, and those that are
    /// kept back: they can have been any of these.
    static func written(_ properties: [String]?) -> [String] {
        (properties ?? []).filter { property in
            property == "NULLS NOT DISTINCT" || property.hasPrefix("WITH (") || property.hasPrefix("TABLESPACE ") || property.contains(" = ")
                || property == TableRules.keptBack
        }
    }

    /// What `wording` says, in the words `IndexDesign.extras` has for it.
    static func said(of index: TableRules.Index) -> Set<String> {
        var said = Set(written(index.properties))
        if let method = index.method { said.insert(method) }
        for part in index.parts {
            if part.isExpression == true { said.insert(part.text) }
            if let options = part.options { said.insert(options) }
        }
        if let included = index.included { said.insert("INCLUDE (\(included.joined(separator: ", ")))") }
        if let filter = index.filter { said.insert("WHERE \(filter)") }
        return said
    }

    /// - Parameter made: the names that the server chose, which it is to
    ///   choose again. They are given on SQL Server.
    func key(_ constraint: TableRules.Constraint, method: String?, made: Set<String>? = nil) -> KeySpec {
        let isPrimary = constraint.kind == .primaryKey
        let isClustered: Bool? = switch method?.uppercased() {
        case "CLUSTERED": true
        case "NONCLUSTERED": false
        default: nil
        }
        var key = KeySpec(
            name: engine.schemaIsDatabase ? nil : Self.chosen(constraint.name, made), columns: constraint.columns ?? [], isPrimary: isPrimary,
            isClustered: isClustered
        )
        if let definition = constraint.definition {
            key.wording = text(definition)
        } else if engine.schemaIsDatabase {
            key.wording = "PRIMARY KEY (\(key.columns.map(dialect.quoteIdentifier).joined(separator: ", ")))"
        }
        return key
    }

    private static func chosen(_ name: String?, _ made: Set<String>?) -> String? {
        name.flatMap { made?.contains($0) == true ? nil : $0 }
    }

    /// Nil when the text is not that of a check.
    func check(_ constraint: TableRules.Constraint, made: Set<String>? = nil) -> CheckDesign? {
        guard let definition = constraint.definition.map(text) else { return nil }
        let whole = TableCheck(
            name: constraint.name, clause: definition, readsBackslashes: engine.readsBackslashes, readsArrays: engine.readsArrays
        )
        var check = CheckDesign(name: Self.chosen(constraint.name, made) ?? "", condition: whole?.condition ?? Self.unwrapped(definition, engine))
        check.attributes = whole?.extras.first
        if engine == .mysql, constraint.isEnforced == false { check.attributes = "NOT ENFORCED" }
        return check
    }

    /// MySQL and SQL Server give the condition in parentheses.
    private static func unwrapped(_ condition: String, _ engine: SchemaSnapshot.Engine) -> String {
        engine.tokens(in: condition).insideParentheses?.sourceText ?? condition
    }

    func foreignKey(_ key: TableRules.ForeignKey, made: Set<String>? = nil) -> ForeignKeyDesign {
        var design = ForeignKeyDesign(
            referencedSchema: schema(key.referencedSchema), referencedTable: key.referencedTable ?? "",
            onDelete: key.onDelete.flatMap(ForeignKeyAction.init(rawValue:)), onUpdate: key.onUpdate.flatMap(ForeignKeyAction.init(rawValue:))
        )
        design.constraintName = Self.chosen(key.name, made)
        design.pairs = zip(key.columns, key.referencedColumns).map { .init(column: $0, referencedColumn: $1) }
        if engine == .postgres, key.isValidated == false { design.attributes = "NOT VALID" }
        return design
    }

    // MARK: - Whole tables

    /// Without the parts whose text is kept back. A table that has one is not
    /// made for the target, only on the way back, which says so.
    func table(_ object: SchemaSnapshot.Object) -> TableDesign {
        var rules = object.rules ?? TableRules()
        rules.constraints.removeAll { TableRules.isKeptBack($0.definition) }
        rules.indexes.removeAll(where: \.isKeptBack)
        rules.options?.removeAll { TableRules.isKeptBack($0) }
        let name = object.key.name
        let facts = Dictionary(rules.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var design = TableDesign(name: name, database: schema(object.key.database))
        design.columns = (object.definition?.columns ?? []).map { self.design(of: $0, in: name, facts[$0.name]) }
        design.foreignKeys = rules.foreignKeys.map { foreignKey($0, made: rules.systemNames) }
        var keys = KeyFacts()
        for constraint in rules.constraints where constraint.kind == .primaryKey {
            let names = Set(constraint.columns ?? [])
            for place in design.columns.indices { design.columns[place].isPrimaryKey = names.contains(design.columns[place].name) }
            guard engine != .sqlite else { continue }
            let method = rules.indexes.first { $0.name == constraint.name }?.method
            keys.primaryKey = key(constraint, method: method, made: rules.systemNames)
        }
        design.keys = keys
        if engine == .sqlite {
            addWritten(rules, to: &design)
        } else {
            let checks = rules.constraints.filter { $0.kind == .check && !isAtColumn($0) }
            design.checks = checks.compactMap { check($0, made: rules.systemNames) }
            for constraint in rules.constraints where isAtColumn(constraint) {
                let place = design.columns.firstIndex { $0.name == constraint.columns?.first }
                guard let place, let own = check(constraint) else { continue }
                design.columns[place].type += " CHECK (\(own.condition))"
            }
        }
        if engine.schemaIsDatabase {
            // The server needs the index of an AUTO_INCREMENT column at once,
            // and makes one of its own for a foreign key that has none.
            design.writtenKeys += indexes(rules).map { index in
                let kind = (index.isUnique ? "UNIQUE " : "") + (index.wording?.kind.map { "\($0) " } ?? "")
                let list = "(\(index.columns.map(dialect.quoteIdentifier).joined(separator: ", ")))"
                var written = KeySpec(columns: index.columns)
                written.wording = "\(kind)INDEX \(dialect.quoteIdentifier(index.name)) \(index.wording?.definition ?? list)"
                return written
            }
        } else {
            design.indexes = indexes(rules)
        }
        design.options = options(rules)
        return design
    }

    /// On MariaDB, by the name of its column.
    func isAtColumn(_ constraint: TableRules.Constraint) -> Bool {
        engine == .mariadb && constraint.kind == .check && constraint.columns?.count == 1
    }

    /// Without those that a constraint brings along, but for the ones that
    /// stand for it in a design.
    private func indexes(_ rules: TableRules) -> [IndexDesign] {
        let constraints = Dictionary(
            rules.constraints.filter { $0.kind != .check }.map { ($0.name ?? "", $0) }, uniquingKeysWith: { first, _ in first }
        )
        return rules.indexes.compactMap { index in
            let constraint = constraints[index.name]
            guard constraint?.kind != .primaryKey, !isOfKey(index.name) else { return nil }
            return design(of: index, constraint, made: rules.systemNames)
        }
    }

    /// The index of a key that the catalog calls by a name of its own.
    private func isOfKey(_ index: String) -> Bool {
        engine.schemaIsDatabase && index == "PRIMARY" || engine == .sqlite && index.hasPrefix("sqlite_autoindex_")
    }

    func design(of index: TableRules.Index, _ constraint: TableRules.Constraint?, made: Set<String>? = nil) -> IndexDesign {
        let columns = index.parts.filter { $0.isExpression != true }.map(\.text)
        var design = IndexDesign(name: index.name, columns: columns, isUnique: index.isUnique)
        if engine == .postgres || engine == .sqlserver, let constraint {
            let own = key(constraint, method: index.method)
            var form = IndexConstraint(kind: constraint.kind == .exclusion ? .exclusion : .unique, isClustered: own.isClustered)
            form.wording = own.wording
            form.isNamedByServer = made?.contains(index.name) == true
            design.constraint = form
        } else {
            design.wording = wording(of: index)
        }
        return design
    }

    private func options(_ rules: TableRules) -> TableOptions {
        let options = rules.options ?? []
        switch engine {
        case .postgres: return TableOptions(kind: options.contains("UNLOGGED") ? "UNLOGGED" : nil)
        case .mysql, .mariadb:
            let words = options + (rules.collation.map { ["COLLATE = \($0)"] } ?? [])
            return TableOptions(suffix: words.isEmpty ? nil : words.joined(separator: " "))
        case .sqlite: return TableOptions(suffix: options.isEmpty ? nil : options.joined(separator: ", "))
        case .sqlserver: return TableOptions()
        }
    }

    /// The constraints of a SQLite table as they were typed, at the column or
    /// behind the columns.
    private func addWritten(_ rules: TableRules, to design: inout TableDesign) {
        var checks: [CheckDesign] = []
        for constraint in rules.constraints {
            guard let definition = constraint.definition else { continue }
            let words = CatalogToken.all(in: definition).filter { $0.kind != .comment }
            let name = constraint.name.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
            let listsColumns = constraint.kind == .primaryKey ? words.dropFirst(2).first?.text == "(" : words.dropFirst().first?.text == "("
            let isOfTable = constraint.kind == .check ? constraint.columns == nil : listsColumns
            if !isOfTable, let place = design.columns.firstIndex(where: { $0.name == constraint.columns?.first }) {
                design.columns[place].type += " \(name)\(definition)"
                if constraint.kind == .primaryKey { design.columns[place].isPrimaryKey = false }
            } else if constraint.kind == .check {
                if let own = check(constraint) { checks.append(own) }
            } else {
                var key = KeySpec(name: constraint.name, columns: constraint.columns ?? [], isPrimary: constraint.kind == .primaryKey)
                key.wording = definition
                design.writtenKeys.append(key)
            }
        }
        design.checks = checks
        for column in rules.columns where !design.columns.contains(where: { $0.name == column.name }) {
            guard let expression = column.expression, let declared = column.declared else { continue }
            // A plain one where the expression is kept back, as `design(of:)`
            // has it: an index or a constraint can name the column.
            let kind = column.generation == .stored ? "STORED" : "VIRTUAL"
            let generated = TableRules.isKeptBack(expression) ? "" : " GENERATED ALWAYS AS \(expression) \(kind)"
            design.columns.append(ColumnDesign(name: column.name, type: declared + generated))
        }
    }
}

extension SchemaSnapshot.Engine {
    /// Whether the definition of a column holds its comment.
    var hasColumnComments: Bool { self == .mysql || self == .mariadb }
}
