import BerryDriverKit

struct PostgresSchemaChangeEmitter: StatementPerChangeEmitter {
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String {
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: change.table))"
        // An index lives in the schema of its table. Without the schema
        // PostgreSQL takes the first index of that name on the search path
        // (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PATH),
        // which can belong to another table.
        func index(_ name: String) -> String {
            dialect.qualifiedName(of: TableRef(database: change.table.database, name: name))
        }
        switch change {
        case .createTable(let table, let spec):
            return createTable(spec, named: table, dialect: dialect)
        case .dropTable(let table, _):
            return dropTable(table, dialect: dialect)
        case .renameTable(_, let name):
            return "\(alter) RENAME TO \(dialect.quoteIdentifier(name))"
        case .addColumn(_, let column):
            return "\(alter) ADD COLUMN \(try columnDefinition(column, of: change, dialect: dialect))"
        case .dropColumn(_, let column):
            return "\(alter) DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return "\(alter) RENAME COLUMN \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .alterColumn(_, let old, let new):
            let actions = Self.actions(from: old, to: new)
            guard !actions.isEmpty else { throw SchemaChangeNotExpressible(change: change) }
            let column = "ALTER COLUMN \(dialect.quoteIdentifier(new.name))"
            return "\(alter) " + actions.map { "\(column) \($0)" }.joined(separator: ", ")
        case .createIndex(let table, let spec):
            return createIndex(spec, on: table, dialect: dialect)
        case .dropIndex(_, let spec):
            return "DROP INDEX \(index(spec.name))"
        case .renameIndex(_, let from, let to):
            return "ALTER INDEX \(index(from)) RENAME TO \(dialect.quoteIdentifier(to))"
        case .addForeignKey(let table, let key):
            return "\(alter) \(addForeignKey(key, to: table, dialect: dialect))"
        case .dropForeignKey(_, let key):
            guard let name = key.constraintName else { throw SchemaChangeNotExpressible(change: change) }
            return "\(alter) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .addKey(_, let key):
            return "\(alter) ADD \(keyDefinition(key, dialect: dialect))"
        case .addCheck(_, let check):
            return "\(alter) ADD \(checkDefinition(check, dialect: dialect))"
        case .dropKey(_, let key):
            guard let name = key.name else { throw SchemaChangeNotExpressible(change: change) }
            return "\(alter) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .dropCheck(_, let check):
            guard let name = check.name else { throw SchemaChangeNotExpressible(change: change) }
            return "\(alter) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .renameConstraint(_, let from, let to):
            return "\(alter) RENAME CONSTRAINT \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .rebuildTable:
            throw SchemaChangeNotExpressible(change: change)
        }
    }

    /// One statement, so the table is rewritten once. A default that changes
    /// with the type is dropped first, since PostgreSQL converts the old one
    /// too and may have no way to
    /// (https://www.postgresql.org/docs/current/sql-altertable.html). There is
    /// no USING: without it the server refuses what it cannot convert by
    /// itself.
    private static func actions(from old: ColumnSpec, to new: ColumnSpec) -> [String] {
        var actions: [String] = []
        let isRetyped = old.type != new.type
        let hasNewDefault = old.defaultValue != new.defaultValue
        if hasNewDefault, old.defaultValue != nil, isRetyped || new.defaultValue == nil { actions.append("DROP DEFAULT") }
        let collation = (new.definition ?? old.definition)?.collation
        if isRetyped || collation != old.definition?.collation {
            // Left out, the collation becomes that of the type.
            var action = "TYPE \(new.type)"
            if takesCollation(new.type), let collation { action += " COLLATE \(collation)" }
            actions.append(action)
        }
        if hasNewDefault, let value = new.defaultValue { actions.append("SET DEFAULT \(value)") }
        if old.isNullable != new.isNullable { actions.append(new.isNullable ? "DROP NOT NULL" : "SET NOT NULL") }
        // A new type brings its own storage and compression. A type of a fixed
        // length has neither, and the server refuses to set them. An array of
        // it has both.
        let isFixed = fixedLength.contains(ColumnTypeRules.base(new.type)) && !new.type.contains("[")
        if isRetyped, !isFixed { actions += old.definition?.settings ?? [] }
        return actions
    }

    /// Not for the built-in types that have none. Any other type may be a
    /// domain over text, for which the server then says if it is wrong.
    private static func takesCollation(_ type: String) -> Bool {
        let without = fixedLength.union(["numeric", "decimal", "json", "jsonb", "xml", "bytea", "bit", "varbit", "inet", "cidr"])
        return !without.contains(ColumnTypeRules.base(type)) && !ColumnTypeRules.namesCollation(type)
    }

    private static let fixedLength: Set<String> = [
        "smallint", "integer", "bigint", "int", "int2", "int4", "int8", "smallserial", "serial", "bigserial", "real", "double",
        "float", "float4", "float8", "money", "boolean", "bool", "date", "time", "timetz", "timestamp", "timestamptz",
        "interval", "uuid", "macaddr",
    ]
}
