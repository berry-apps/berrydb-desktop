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
        case .addColumn(_, let column):
            return "\(alter) ADD COLUMN \(try columnDefinition(column, of: change, dialect: dialect))"
        case .dropColumn(_, let column):
            return "\(alter) DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return "\(alter) RENAME COLUMN \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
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
        }
    }
}
