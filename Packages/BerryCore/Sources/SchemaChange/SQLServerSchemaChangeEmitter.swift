import BerryDriverKit

struct SQLServerSchemaChangeEmitter: StatementPerChangeEmitter {
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String {
        let table = dialect.qualifiedName(of: change.table)
        switch change {
        case .createTable(let table, let spec):
            // A column of a new table that says nothing is NOT NULL when the
            // session has ANSI_NULL_DFLT_ON off (verified against SQL Server
            // 2022), and the statement can be run elsewhere. ALTER TABLE ADD
            // does not depend on it.
            return createTable(spec, named: table, dialect: dialect, writingNull: true)
        case .dropTable(let table, _):
            return dropTable(table, dialect: dialect)
        case .addColumn(_, let column):
            // T-SQL takes no COLUMN after ADD
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
            return "ALTER TABLE \(table) ADD \(try columnDefinition(column, of: change, dialect: dialect))"
        case .dropColumn(_, let column):
            return "ALTER TABLE \(table) DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return rename(from, to: to, kind: "COLUMN", of: table, dialect: dialect)
        case .createIndex(let table, let spec):
            return createIndex(spec, on: table, dialect: dialect)
        case .dropIndex(_, let spec):
            // An index name is unique only within its table, so the statement
            // names the table too
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-index-transact-sql).
            return "DROP INDEX \(dialect.quoteIdentifier(spec.name)) ON \(table)"
        case .renameIndex(_, let from, let to):
            return rename(from, to: to, kind: "INDEX", of: table, dialect: dialect)
        case .addForeignKey(let ref, let key):
            return "ALTER TABLE \(table) \(addForeignKey(key, to: ref, dialect: dialect))"
        case .dropForeignKey(_, let key):
            guard let name = key.constraintName else { throw SchemaChangeNotExpressible(change: change) }
            return "ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        }
    }

    /// The first argument is a path whose parts are quoted as identifiers,
    /// so a dot in a name does not split it. The second is the bare name;
    /// quoted, the brackets would become part of it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    private func rename(
        _ from: String, to: String, kind: String, of table: String, dialect: any SQLDialect
    ) -> String {
        let path = unicodeLiteral("\(table).\(dialect.quoteIdentifier(from))")
        return "EXEC sp_rename \(path), \(unicodeLiteral(to)), N'\(kind)'"
    }

    private func unicodeLiteral(_ text: String) -> String {
        "N" + SQLQuoting.quoted(text, open: "'", close: "'")
    }
}
