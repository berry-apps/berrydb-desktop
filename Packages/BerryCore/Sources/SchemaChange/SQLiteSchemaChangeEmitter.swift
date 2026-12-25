import BerryDriverKit

struct SQLiteSchemaChangeEmitter: StatementPerChangeEmitter {
    /// https://www.sqlite.org/lang_altertable.html
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String {
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: change.table))"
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
        case .dropIndex(let table, let spec):
            return "DROP INDEX \(dialect.qualifiedName(of: TableRef(database: table.database, name: spec.name)))"
        case .alterColumn, .renameIndex, .addForeignKey, .dropForeignKey:
            throw SchemaChangeNotExpressible(change: change)
        }
    }
}
