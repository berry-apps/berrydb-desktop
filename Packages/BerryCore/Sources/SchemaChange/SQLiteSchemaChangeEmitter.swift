import BerryDriverKit

struct SQLiteSchemaChangeEmitter: StatementPerChangeEmitter {
    /// With this setting on, a renamed table leaves its old name in the keys
    /// and views of others
    /// (https://www.sqlite.org/pragma.html#pragma_legacy_alter_table). The
    /// library of macOS has it on for every connection (observed with SQLite
    /// 3.54.0). `TableAlteration` puts it back.
    static let renamesEverywhere = "PRAGMA legacy_alter_table = OFF"

    func sqls(for change: SchemaChange, dialect: any SQLDialect) throws -> [String] {
        let statement = try sql(for: change, dialect: dialect)
        if case .renameTable = change { return [Self.renamesEverywhere, statement] }
        return [statement]
    }

    /// https://www.sqlite.org/lang_altertable.html
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String {
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: change.table))"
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
        case .createIndex(let table, let spec):
            return createIndex(spec, on: table, dialect: dialect)
        case .dropIndex(let table, let spec):
            return "DROP INDEX \(dialect.qualifiedName(of: TableRef(database: table.database, name: spec.name)))"
        case .alterColumn, .renameIndex, .addForeignKey, .dropForeignKey, .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint:
            throw SchemaChangeNotExpressible(change: change)
        }
    }
}
