import BerryDriverKit

/// MySQL and MariaDB commit each schema change on its own, but one ALTER
/// TABLE with several clauses is applied as a whole or not at all on InnoDB
/// (https://dev.mysql.com/doc/refman/8.4/en/atomic-ddl.html). So all changes
/// of an existing table become the clauses of one statement.
///
/// A key that is dropped and added again under its name is the exception: one
/// statement cannot do both (error 1826 on MySQL 8.4 and 26.10, errno 121 on
/// MariaDB 11.8). Such keys are dropped in a statement of their own, and the
/// next one does all the rest, so a refusal leaves the table without those
/// keys and otherwise as it was.
///
/// With more than one table, or a table that gets another name, the clauses
/// of each step of the plan stay behind those of the step before: all keys go
/// first, then the tables are renamed one after the other, and all keys are
/// added last.
struct MySQLSchemaChangeEmitter: SchemaChangeEmitter {
    /// A new table and its indexes are statements of their own, in the form
    /// the other engines take, and changes are not collected past a CREATE or
    /// DROP TABLE, which they may depend on.
    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement] {
        var statements: [PlannedStatement] = []
        var created: Set<TableRef> = []
        var altered: [TableRef] = []
        var clauses: [TableRef: [String]] = [:]
        var risks: [TableRef: Set<ChangeRisk>] = [:]
        var changes: [TableRef: [SchemaChange]] = [:]
        /// The old name of a table whose rename is among the clauses.
        var renamed: [TableRef: TableRef] = [:]
        func finishAlterations() {
            statements += altered.map { table in
                let list = clauses[table] ?? []
                let separator = list.count > 1 ? "\n  " : " "
                return PlannedStatement(
                    sql: "ALTER TABLE \(dialect.qualifiedName(of: table))\(separator)" + list.joined(separator: ",\n  "),
                    risks: risks[table] ?? [], changes: changes[table] ?? []
                )
            }
            altered = []
            clauses = [:]
            risks = [:]
            changes = [:]
            renamed = [:]
        }
        let added = Set(plan.changes.compactMap { change -> String? in
            if case .addForeignKey(_, let key) = change { key.constraintName } else { nil }
        })
        let isSpread = Set(plan.changes.map(\.table)).count > 1
        var addsKeys = false
        for change in plan.changes {
            if case .addForeignKey = change, isSpread, !addsKeys {
                addsKeys = true
                finishAlterations()
            }
            switch change {
            case .dropForeignKey(let table, let key) where isSpread || added.contains(key.constraintName ?? ""):
                statements.append(PlannedStatement(
                    sql: "ALTER TABLE \(dialect.qualifiedName(of: table)) \(try clause(for: change, dialect: dialect))",
                    risks: added.contains(key.constraintName ?? "") ? [.foreignKeyGap] : [], changes: [change]
                ))
            case .createTable(let table, let spec):
                finishAlterations()
                created.insert(table)
                statements.append(PlannedStatement(
                    sql: createTable(spec, named: table, dialect: dialect, leavingOutOwnSchema: true), changes: [change]
                ))
            case .dropTable(let table, _):
                finishAlterations()
                statements.append(PlannedStatement(sql: dropTable(table, dialect: dialect), risks: plan.risks(of: change), changes: [change]))
            case .createIndex(let table, let spec) where created.contains(table) && clauses[table] == nil:
                statements.append(PlannedStatement(sql: createIndex(spec, on: table, dialect: dialect), changes: [change]))
            default:
                if case .renameTable(let table, let name) = change {
                    // Another table may have to give the name up first.
                    if !altered.isEmpty, altered != [table] { finishAlterations() }
                    renamed[TableRef(database: table.database, name: name)] = table
                }
                let table = renamed[change.table] ?? change.table
                if clauses[table] == nil { altered.append(table) }
                clauses[table, default: []].append(try clause(for: change, dialect: dialect))
                risks[table, default: []].formUnion(plan.risks(of: change))
                changes[table, default: []].append(change)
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
        case .createTable, .dropTable, .renameConstraint, .rebuildTable:
            // The first two are not clauses of an ALTER TABLE;
            // `statements(for:dialect:)` writes them. A unique constraint is
            // renamed as its index, and no clause renames a check.
            throw SchemaChangeNotExpressible(change: change)
        case .renameTable(let table, let name):
            // Without a database the server takes the current one.
            return "RENAME TO \(dialect.qualifiedName(of: TableRef(database: table.database, name: name)))"
        case .addColumn(_, let column):
            return "ADD COLUMN \(try columnDefinition(column, of: change, dialect: dialect))" + (column.placement.map { " \($0)" } ?? "")
        case .dropColumn(_, let column):
            return "DROP COLUMN \(dialect.quoteIdentifier(column.name))"
        case .renameColumn(_, let from, let to):
            return "RENAME COLUMN \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .alterColumn(_, let old, let new):
            guard let definition = Self.definition(from: old, to: new) else { throw SchemaChangeNotExpressible(change: change) }
            let name = dialect.quoteIdentifier(new.name)
            guard old.name != new.name else { return "MODIFY COLUMN \(name) \(definition)" }
            return "CHANGE COLUMN \(dialect.quoteIdentifier(old.name)) \(name) \(definition)"
        case .createIndex(_, let spec):
            return "ADD \(indexKind(spec)) \(dialect.quoteIdentifier(spec.name)) \(columnList(spec, dialect: dialect))"
        case .dropIndex(_, let spec):
            return "DROP INDEX \(dialect.quoteIdentifier(spec.name))"
        case .renameIndex(_, let from, let to):
            return "RENAME INDEX \(dialect.quoteIdentifier(from)) TO \(dialect.quoteIdentifier(to))"
        case .addForeignKey(let table, let key):
            return addForeignKey(key, to: table, dialect: dialect, leavingOutOwnSchema: true)
        case .dropForeignKey(_, let key):
            guard let name = key.constraintName else { throw SchemaChangeNotExpressible(change: change) }
            return "DROP FOREIGN KEY \(dialect.quoteIdentifier(name))"
        case .addKey(_, let key):
            return "ADD \(keyDefinition(key, dialect: dialect))"
        case .dropKey(_, let key):
            if key.isPrimary { return "DROP PRIMARY KEY" }
            guard let name = key.name else { throw SchemaChangeNotExpressible(change: change) }
            return "DROP INDEX \(dialect.quoteIdentifier(name))"
        case .addCheck(_, let check):
            return "ADD \(checkDefinition(check, dialect: dialect))"
        case .dropCheck(_, let check):
            // MariaDB has no DROP CHECK, and both take a check that is dropped
            // and added again under its name in one statement
            // (https://github.com/mysql/mysql-server/blob/8.4/mysql-test/r/check_constraints.result,
            // `mysql_prepare_alter_table` in
            // https://github.com/MariaDB/server/blob/11.8/sql/sql_table.cc).
            guard let name = check.name else { throw SchemaChangeNotExpressible(change: change) }
            return "DROP CONSTRAINT \(dialect.quoteIdentifier(name))"
        }
    }

    /// MODIFY and CHANGE describe the column anew: "attributes present in the
    /// original definition but not specified for the new definition are not
    /// carried forward" (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html).
    /// So the server's own text goes back with only the changed parts in it.
    /// What `old` and `new` have in common stays as the text has it, also
    /// where they say something else.
    private static func definition(from old: ColumnSpec, to new: ColumnSpec) -> String? {
        // Both are of the same column unless its collation, its comment or the
        // like is to change.
        guard let read = old.definition, var text = new.definition?.text ?? read.text else { return nil }
        if old.type != new.type, text.type != new.type {
            text.type = new.type
            // `int CHARACTER SET latin1` is a syntax error.
            if !ColumnTypeRules.isCharacterType(new.type) || ColumnTypeRules.namesCollation(new.type) { text.removeCharacterSet() }
        }
        if old.isNullable != new.isNullable, text.isNullable != new.isNullable {
            text.setNullable(new.isNullable)
        } else if text.isNullable, read.timestampsAreImplicit, read.obstacle != .generated {
            // The place for NULL is behind an expression, and MariaDB has none.
            text.setNullable(true)
        }
        if old.defaultValue != new.defaultValue, text.defaultValue != new.defaultValue { text.setDefault(new.defaultValue) }
        return text.definition
    }
}
