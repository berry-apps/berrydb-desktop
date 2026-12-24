import BerryDriverKit
import Foundation

/// A statement ready to run, and what it can cost.
public struct PlannedStatement: Sendable, Equatable {
    public let sql: String
    public let risks: Set<ChangeRisk>

    public init(sql: String, risks: Set<ChangeRisk> = []) {
        self.sql = sql
        self.risks = risks
    }
}

/// Writes a plan's changes as the statements of one engine. It takes a
/// dialect and no session, so a design can be written for an engine that no
/// connection is open to.
public protocol SchemaChangeEmitter: Sendable {
    /// The statements for the plan's changes, in order. Throws
    /// `SchemaChangeNotExpressible` for a change the engine has no statement
    /// for. The plan's blocked edits are not written; a caller that applies
    /// the statements refuses such a plan first.
    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement]
}

/// The engine has no statement for the change, or the change lacks what the
/// statement needs, such as the name of a constraint to drop.
public struct SchemaChangeNotExpressible: LocalizedError, Sendable, Equatable {
    public let change: SchemaChange

    public var errorDescription: String? {
        "This change to the table \"\(change.table.name)\" can't be written as a statement for this database."
    }
}

extension DriverID {
    /// Nil for an engine whose tables are not changed with SQL. PartiQL has
    /// SELECT, INSERT, UPDATE and DELETE only
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.html).
    public var schemaChangeEmitter: (any SchemaChangeEmitter)? {
        switch self {
        case .postgres: PostgresSchemaChangeEmitter()
        case .mysql: MySQLSchemaChangeEmitter()
        case .sqlite, .libsql: SQLiteSchemaChangeEmitter()
        case .sqlserver: SQLServerSchemaChangeEmitter()
        case .dynamodb, .redis, .mongodb, .qdrant, .elasticsearch: nil
        }
    }
}

// MARK: - Engines that take one statement per change

private protocol StatementPerChangeEmitter: SchemaChangeEmitter {
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String
}

extension StatementPerChangeEmitter {
    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement] {
        let statements = try plan.changes.map { change in
            PlannedStatement(sql: try sql(for: change, dialect: dialect), risks: plan.risks(of: change))
        }
        return statements.markingNonTransactional(dialect)
    }
}

private struct PostgresSchemaChangeEmitter: StatementPerChangeEmitter {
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

private struct SQLiteSchemaChangeEmitter: StatementPerChangeEmitter {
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
        case .renameIndex, .addForeignKey, .dropForeignKey:
            throw SchemaChangeNotExpressible(change: change)
        }
    }
}

private struct SQLServerSchemaChangeEmitter: StatementPerChangeEmitter {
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

// MARK: - MySQL

/// MySQL and MariaDB commit each schema change on its own, but one ALTER
/// TABLE with several clauses is applied as a whole or not at all on InnoDB
/// (https://dev.mysql.com/doc/refman/8.4/en/atomic-ddl.html). So all changes
/// of an existing table become the clauses of one statement.
private struct MySQLSchemaChangeEmitter: SchemaChangeEmitter {
    /// A new table and its indexes are statements of their own, in the form
    /// the other engines take, and changes are not collected past a CREATE or
    /// DROP TABLE, which they may depend on.
    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement] {
        var statements: [PlannedStatement] = []
        var created: Set<TableRef> = []
        var altered: [TableRef] = []
        var clauses: [TableRef: [String]] = [:]
        var risks: [TableRef: Set<ChangeRisk>] = [:]
        func finishAlterations() {
            statements += altered.map { table in
                let list = clauses[table] ?? []
                let separator = list.count > 1 ? "\n  " : " "
                return PlannedStatement(
                    sql: "ALTER TABLE \(dialect.qualifiedName(of: table))\(separator)" + list.joined(separator: ",\n  "),
                    risks: risks[table] ?? []
                )
            }
            altered = []
            clauses = [:]
            risks = [:]
        }
        for change in plan.changes {
            switch change {
            case .createTable(let table, let spec):
                finishAlterations()
                created.insert(table)
                statements.append(PlannedStatement(
                    sql: createTable(spec, named: table, dialect: dialect, leavingOutOwnSchema: true)
                ))
            case .dropTable(let table, _):
                finishAlterations()
                statements.append(PlannedStatement(sql: dropTable(table, dialect: dialect), risks: plan.risks(of: change)))
            case .createIndex(let table, let spec) where created.contains(table) && clauses[table] == nil:
                statements.append(PlannedStatement(sql: createIndex(spec, on: table, dialect: dialect)))
            default:
                if clauses[change.table] == nil { altered.append(change.table) }
                clauses[change.table, default: []].append(try clause(for: change, dialect: dialect))
                risks[change.table, default: []].formUnion(plan.risks(of: change))
            }
        }
        finishAlterations()
        return statements.markingNonTransactional(dialect)
    }

    /// https://dev.mysql.com/doc/refman/8.4/en/alter-table.html. A server
    /// without RENAME COLUMN, such as MySQL 5.7, refuses the whole statement
    /// as a syntax error.
    private func clause(for change: SchemaChange, dialect: any SQLDialect) throws -> String {
        switch change {
        case .createTable, .dropTable:
            // Not clauses of an ALTER TABLE; `statements(for:dialect:)`
            // writes them.
            throw SchemaChangeNotExpressible(change: change)
        case .addColumn(_, let column):
            return "ADD COLUMN \(try columnDefinition(column, of: change, dialect: dialect))"
        case .dropColumn(_, let column):
            return "DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return "RENAME COLUMN \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .createIndex(_, let spec):
            let unique = spec.isUnique ? "UNIQUE " : ""
            return "ADD \(unique)INDEX \(dialect.quoteIdentifier(spec.name)) \(columnList(spec, dialect: dialect))"
        case .dropIndex(_, let spec):
            return "DROP INDEX \(dialect.quoteIdentifier(spec.name))"
        case .renameIndex(_, let from, let to):
            return "RENAME INDEX \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .addForeignKey(let table, let key):
            return addForeignKey(key, to: table, dialect: dialect, leavingOutOwnSchema: true)
        case .dropForeignKey(_, let key):
            guard let name = key.constraintName else { throw SchemaChangeNotExpressible(change: change) }
            return "DROP FOREIGN KEY \(dialect.quoteIdentifier(name))"
        }
    }
}

// MARK: - Shared spelling

extension [PlannedStatement] {
    /// Statements the engine commits one by one cannot be undone together.
    fileprivate func markingNonTransactional(_ dialect: any SQLDialect) -> [PlannedStatement] {
        guard count > 1, dialect.transactions.ddl != .transactional else { return self }
        return map { PlannedStatement(sql: $0.sql, risks: $0.risks.union([.nonTransactional])) }
    }
}

private func columnDefinition(
    _ column: ColumnSpec, of change: SchemaChange, dialect: any SQLDialect
) throws -> String {
    // Left out, the new column would silently not be part of the key.
    guard !column.isPrimaryKey else { throw SchemaChangeNotExpressible(change: change) }
    return columnDefinition(column, dialect: dialect)
}

/// Without the primary key, which a new table states apart. `writingNull`
/// says so when a column takes NULL, except one of the primary key, which
/// never does.
private func columnDefinition(_ column: ColumnSpec, dialect: any SQLDialect, writingNull: Bool = false) -> String {
    var definition = "\(dialect.quoteIdentifier(column.name)) \(column.type)"
    if !column.isNullable {
        definition += " NOT NULL"
    } else if writingNull, !column.isPrimaryKey {
        definition += " NULL"
    }
    if let value = column.defaultValue { definition += " DEFAULT \(value)" }
    return definition
}

private func columnList(_ index: IndexSpec, dialect: any SQLDialect) -> String {
    "(" + index.columns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")"
}

private func createIndex(_ index: IndexSpec, on table: TableRef, dialect: any SQLDialect) -> String {
    "CREATE \(index.isUnique ? "UNIQUE " : "")INDEX \(dialect.quoteIdentifier(index.name))"
        + " ON \(dialect.qualifiedName(of: table)) \(columnList(index, dialect: dialect))"
}

private func createTable(
    _ spec: TableSpec, named table: TableRef, dialect: any SQLDialect, leavingOutOwnSchema: Bool = false,
    writingNull: Bool = false
) -> String {
    var lines = spec.columns.map { columnDefinition($0, dialect: dialect, writingNull: writingNull) }
    let primaryKey = spec.columns.filter(\.isPrimaryKey).map { dialect.quoteIdentifier($0.name) }
    if !primaryKey.isEmpty { lines.append("PRIMARY KEY (\(primaryKey.joined(separator: ", ")))") }
    lines += spec.foreignKeys.map {
        foreignKey($0, of: table, dialect: dialect, leavingOutOwnSchema: leavingOutOwnSchema)
    }
    return "CREATE TABLE \(dialect.qualifiedName(of: table)) (\n  " + lines.joined(separator: ",\n  ") + "\n)"
}

private func dropTable(_ table: TableRef, dialect: any SQLDialect) -> String {
    "DROP TABLE \(dialect.qualifiedName(of: table))"
}

private func addForeignKey(
    _ key: ForeignKeySpec, to table: TableRef, dialect: any SQLDialect, leavingOutOwnSchema: Bool = false
) -> String {
    "ADD " + foreignKey(key, of: table, dialect: dialect, leavingOutOwnSchema: leavingOutOwnSchema)
}

/// The referenced table is named with its schema, since PostgreSQL and SQL
/// Server look for a bare name elsewhere than in the schema of the table.
/// `leavingOutOwnSchema` is for MySQL and MariaDB, which look in the database
/// of the table, whichever is current (verified for CREATE and ALTER TABLE
/// against MySQL 8.4, 9.7 and 26.10, MariaDB 11.8 and 13.1). There the name
/// would tie an exported table to the database it came from. A table that
/// names no database is created in its `catalog`.
private func foreignKey(
    _ key: ForeignKeySpec, of table: TableRef, dialect: any SQLDialect, leavingOutOwnSchema: Bool
) -> String {
    var schema = key.referencedSchema ?? table.database
    if leavingOutOwnSchema, schema == table.database ?? table.catalog { schema = nil }
    let referenced = TableRef(database: schema, name: key.referencedTable)
    let constraint = key.constraintName.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
    return constraint + "FOREIGN KEY (\(dialect.quoteIdentifier(key.column)))"
        + " REFERENCES \(dialect.qualifiedName(of: referenced)) (\(dialect.quoteIdentifier(key.referencedColumn)))"
        + referentialAction("ON DELETE", key.onDelete) + referentialAction("ON UPDATE", key.onUpdate)
}

/// NO ACTION is what a key without the clause has. An action that was not
/// read is written as a comment, so that the statement does not pass for the
/// whole definition.
private func referentialAction(_ event: String, _ action: ForeignKeyAction?) -> String {
    switch action {
    case .noAction: ""
    case nil: " /* \(event) unknown */"
    case let action?: " \(event) \(action.rawValue)"
    }
}
