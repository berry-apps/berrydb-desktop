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
        case .renameTable(_, let name):
            return rename(table, to: name, kind: "OBJECT")
        case .addColumn(_, var column):
            // A default that has a name can be taken off again.
            if let value = column.defaultValue, let read = column.definition, !read.isDefaultNamedByServer, let name = read.defaultConstraint {
                column.defaultValue = nil
                return "ALTER TABLE \(table) ADD \(try columnDefinition(column, of: change, dialect: dialect))"
                    + " CONSTRAINT \(dialect.quoteIdentifier(name)) DEFAULT \(value)"
            }
            // T-SQL takes no COLUMN after ADD
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
            return "ALTER TABLE \(table) ADD \(try columnDefinition(column, of: change, dialect: dialect))"
        case .dropColumn(_, let column):
            return "ALTER TABLE \(table) DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return rename("\(table).\(dialect.quoteIdentifier(from))", to: to, kind: "COLUMN")
        case .alterColumn:
            // More than one statement, written by `sqls(for:dialect:)`.
            throw SchemaChangeNotExpressible(change: change)
        case .createIndex(let table, let spec):
            return createIndex(spec, on: table, dialect: dialect)
        case .dropIndex(_, let spec):
            // An index name is unique only within its table, so the statement
            // names the table too
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-index-transact-sql).
            return "DROP INDEX \(dialect.quoteIdentifier(spec.name)) ON \(table)"
        case .renameIndex(_, let from, let to):
            return rename("\(table).\(dialect.quoteIdentifier(from))", to: to, kind: "INDEX")
        case .addForeignKey(let ref, let key):
            return "ALTER TABLE \(table) \(addForeignKey(key, to: ref, dialect: dialect))"
        case .dropForeignKey(_, let key):
            guard let name = key.constraintName else { throw SchemaChangeNotExpressible(change: change) }
            return "ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .addKey(_, let key):
            return "ALTER TABLE \(table) ADD \(keyDefinition(key, dialect: dialect, clustering: true))"
        case .dropKey(_, let key):
            guard let name = key.name else { throw SchemaChangeNotExpressible(change: change) }
            return "ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .addCheck(_, let check):
            return "ALTER TABLE \(table) ADD \(checkDefinition(check, dialect: dialect))"
        case .dropCheck(_, let check):
            guard let name = check.name else { throw SchemaChangeNotExpressible(change: change) }
            return "ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        case .renameConstraint(let ref, let from, let to):
            // A constraint is an object of the schema, not of its table.
            return rename(dialect.qualifiedName(of: TableRef(database: ref.database, name: from)), to: to, kind: "OBJECT")
        case .rebuildTable:
            throw SchemaChangeNotExpressible(change: change)
        }
    }

    /// A default is a constraint of its own, which no statement changes. It
    /// also keeps ALTER COLUMN from giving the column another type, though not
    /// another length, and DROP COLUMN from removing it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    func sqls(for change: SchemaChange, dialect: any SQLDialect) throws -> [String] {
        if case .dropColumn(let ref, let column) = change, let name = column.definition?.defaultConstraint {
            let table = dialect.qualifiedName(of: ref)
            return ["ALTER TABLE \(table) DROP CONSTRAINT \(dialect.quoteIdentifier(name))", try sql(for: change, dialect: dialect)]
        }
        guard case .alterColumn(let ref, let old, let new) = change else { return [try sql(for: change, dialect: dialect)] }
        let definition = old.definition
        let collation = (new.definition ?? old.definition)?.collation
        let alter = "ALTER TABLE \(dialect.qualifiedName(of: ref))"
        let column = dialect.quoteIdentifier(new.name)
        let isRetyped = old.type != new.type
        let hasNewBase = ColumnTypeRules.base(old.type) != ColumnTypeRules.base(new.type)
        let movesDefault = old.defaultValue != new.defaultValue || (isRetyped && hasNewBase)
        var sqls: [String] = []
        if movesDefault, old.defaultValue != nil {
            guard let name = definition?.defaultConstraint else { throw SchemaChangeNotExpressible(change: change) }
            sqls.append("\(alter) DROP CONSTRAINT \(dialect.quoteIdentifier(name))")
        }
        if isRetyped || old.isNullable != new.isNullable || collation != definition?.collation {
            // Both the collation and the NULL rule fall back to those of the
            // database when they are left out.
            let takesCollation = ColumnTypeRules.isCharacterType(new.type) && !ColumnTypeRules.namesCollation(new.type)
            var type = new.type
            if takesCollation, let collation { type += " COLLATE \(collation)" }
            sqls.append("\(alter) ALTER COLUMN \(column) \(type) \(new.isNullable ? "NULL" : "NOT NULL")")
        }
        if movesDefault, let value = new.defaultValue {
            // A name the server made up is made up again.
            let own = new.definition ?? definition
            let name = own?.isDefaultNamedByServer == false ? own?.defaultConstraint : nil
            let constraint = name.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
            sqls.append("\(alter) ADD \(constraint)DEFAULT \(value) FOR \(column)")
        }
        return sqls
    }

    /// The first argument is a path whose parts are quoted as identifiers,
    /// so a dot in a name does not split it. The second is the bare name;
    /// quoted, the brackets would become part of it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    private func rename(_ path: String, to name: String, kind: String) -> String {
        "EXEC sp_rename \(SQLQuoting.unicode(path)), \(SQLQuoting.unicode(name)), N'\(kind)'"
    }
}
