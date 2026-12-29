import BerryDriverKit
import Foundation

/// A statement ready to run, and what it can cost.
public struct PlannedStatement: Sendable, Equatable {
    public let sql: String
    public var risks: Set<ChangeRisk>
    /// What the statement does, in the order of its clauses.
    public let changes: [SchemaChange]
    /// Set in a plan written by `OnlineSchemaChange`.
    public let online: OnlineStep?

    public init(sql: String, risks: Set<ChangeRisk> = [], changes: [SchemaChange] = [], online: OnlineStep? = nil) {
        self.sql = sql
        self.risks = risks
        self.changes = changes
        self.online = online
    }

    /// The text of an ALTER TABLE of MySQL or MariaDB with one more clause.
    func sql(adding clause: String) -> String { sql + (changes.count > 1 ? ",\n  " : ", ") + clause }

    /// Whether both run the same and say the same about it.
    public static func == (left: PlannedStatement, right: PlannedStatement) -> Bool {
        left.sql == right.sql && left.risks == right.risks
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
        case .sqlite: SQLiteSchemaChangeEmitter(setsLegacyAlter: true)
        case .libsql: SQLiteSchemaChangeEmitter(setsLegacyAlter: false)
        case .sqlserver: SQLServerSchemaChangeEmitter()
        case .dynamodb, .redis, .mongodb, .qdrant, .elasticsearch: nil
        }
    }
}

// MARK: - Engines that take one statement per change

protocol StatementPerChangeEmitter: SchemaChangeEmitter {
    func sql(for change: SchemaChange, dialect: any SQLDialect) throws -> String
    /// For a change that takes more than one statement.
    func sqls(for change: SchemaChange, dialect: any SQLDialect) throws -> [String]
}

extension StatementPerChangeEmitter {
    func sqls(for change: SchemaChange, dialect: any SQLDialect) throws -> [String] { [try sql(for: change, dialect: dialect)] }

    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement] {
        let statements = try plan.changes.flatMap { change in
            try sqls(for: change, dialect: dialect).map { PlannedStatement(sql: $0, risks: plan.risks(of: change), changes: [change]) }
        }
        return statements.markingNonTransactional(dialect)
    }
}

// MARK: - Shared spelling

extension [PlannedStatement] {
    /// Statements the engine commits one by one cannot be undone together.
    func markingNonTransactional(_ dialect: any SQLDialect) -> [PlannedStatement] {
        guard count > 1, dialect.transactions.ddl != .transactional else { return self }
        return map { statement in
            var statement = statement
            statement.risks.insert(.nonTransactional)
            return statement
        }
    }
}

func columnDefinition(
    _ column: ColumnSpec, of change: SchemaChange, dialect: any SQLDialect
) throws -> String {
    // Left out, the new column would silently not be part of the key.
    guard !column.isPrimaryKey else { throw SchemaChangeNotExpressible(change: change) }
    return columnDefinition(column, dialect: dialect)
}

/// Without the primary key, which a new table states apart. `writingNull`
/// says so when a column takes NULL, except one of the primary key, which
/// never does, and a computed one of SQL Server, whose expression decides it
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-computed-column-definition-transact-sql).
func columnDefinition(_ column: ColumnSpec, dialect: any SQLDialect, writingNull: Bool = false) -> String {
    var definition = "\(dialect.quoteIdentifier(column.name)) \(column.type)"
    if !column.isNullable {
        definition += " NOT NULL"
    } else if writingNull, !column.isPrimaryKey, !column.type.hasPrefix("AS ") {
        definition += " NULL"
    }
    if let value = column.defaultValue { definition += " DEFAULT \(value)" }
    return definition
}

func columnList(_ index: IndexSpec, dialect: any SQLDialect) -> String {
    index.wording?.definition ?? "(" + index.columns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")"
}

/// The words between CREATE or ADD and the name of the index.
func indexKind(_ index: IndexSpec) -> String {
    (index.isUnique ? "UNIQUE " : "") + (index.wording?.kind.map { "\($0) " } ?? "") + "INDEX"
}

func createIndex(_ index: IndexSpec, on table: TableRef, dialect: any SQLDialect) -> String {
    "CREATE \(indexKind(index)) \(dialect.quoteIdentifier(index.name))"
        + " ON \(dialect.qualifiedName(of: table)) \(columnList(index, dialect: dialect))"
}

func createTable(
    _ spec: TableSpec, named table: TableRef, dialect: any SQLDialect, leavingOutOwnSchema: Bool = false,
    writingNull: Bool = false
) -> String {
    var lines = spec.columns.map { columnDefinition($0, dialect: dialect, writingNull: writingNull) }
    let primaryKey = spec.columns.filter(\.isPrimaryKey).map { dialect.quoteIdentifier($0.name) }
    if !primaryKey.isEmpty, !spec.keys.contains(where: \.isPrimary) {
        lines.append("PRIMARY KEY (\(primaryKey.joined(separator: ", ")))")
    }
    lines += spec.keys.map { keyDefinition($0, dialect: dialect, clustering: true) }
    lines += spec.checks.map { checkDefinition($0, dialect: dialect) }
    lines += spec.foreignKeys.map {
        foreignKey($0, of: table, dialect: dialect, leavingOutOwnSchema: leavingOutOwnSchema)
    }
    let kind = spec.options.kind.map { "\($0) " } ?? ""
    let suffix = spec.options.suffix.map { " \($0)" } ?? ""
    return "CREATE \(kind)TABLE \(dialect.qualifiedName(of: table)) (\n  " + lines.joined(separator: ",\n  ") + "\n)" + suffix
}

/// `clustering` is for SQL Server, the one engine that lets a key say it.
func keyDefinition(_ key: KeySpec, dialect: any SQLDialect, clustering: Bool = false) -> String {
    let constraint = key.name.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
    if let wording = key.wording { return constraint + wording }
    var kind = key.isPrimary ? "PRIMARY KEY" : "UNIQUE"
    if clustering, let isClustered = key.isClustered { kind += isClustered ? " CLUSTERED" : " NONCLUSTERED" }
    return "\(constraint)\(kind) (\(key.columns.map(dialect.quoteIdentifier).joined(separator: ", ")))"
}

func checkDefinition(_ check: CheckSpec, dialect: any SQLDialect) -> String {
    let constraint = check.name.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
    return "\(constraint)CHECK (\(check.condition))" + (check.attributes.map { " \($0)" } ?? "")
}

func dropTable(_ table: TableRef, dialect: any SQLDialect) -> String {
    "DROP TABLE \(dialect.qualifiedName(of: table))"
}

func addForeignKey(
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
func foreignKey(
    _ key: ForeignKeySpec, of table: TableRef, dialect: any SQLDialect, leavingOutOwnSchema: Bool
) -> String {
    var schema = key.referencedSchema ?? table.database
    if leavingOutOwnSchema, schema == table.database ?? table.catalog { schema = nil }
    let referenced = TableRef(database: schema, name: key.referencedTable)
    let constraint = key.constraintName.map { "CONSTRAINT \(dialect.quoteIdentifier($0)) " } ?? ""
    func list(_ columns: [String]) -> String { columns.map(dialect.quoteIdentifier).joined(separator: ", ") }
    return constraint + "FOREIGN KEY (\(list(key.pairs.map(\.column))))"
        + " REFERENCES \(dialect.qualifiedName(of: referenced)) (\(list(key.pairs.map(\.referencedColumn))))"
        + (key.match.map { " \($0)" } ?? "")
        + referentialAction("ON DELETE", key.onDelete) + referentialAction("ON UPDATE", key.onUpdate)
        + (key.attributes.map { " \($0)" } ?? "")
}

/// NO ACTION is what a key without the clause has. An action that was not
/// read is written as a comment, so that the statement does not pass for the
/// whole definition.
func referentialAction(_ event: String, _ action: ForeignKeyAction?) -> String {
    switch action {
    case .noAction: ""
    case nil: " /* \(event) unknown */"
    case let action?: " \(event) \(action.rawValue)"
    }
}
