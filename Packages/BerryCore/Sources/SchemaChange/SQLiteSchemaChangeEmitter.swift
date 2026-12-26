import BerryDriverKit

struct SQLiteSchemaChangeEmitter: StatementPerChangeEmitter {
    /// False for libSQL, whose server reads the setting but does not let a
    /// client set it, and leaves it off in its own build
    /// (`libsql-server/src/query_analysis.rs` and `libsql-ffi/build.rs` in
    /// https://github.com/tursodatabase/libsql). `TableAlteration` reads it.
    let setsLegacyAlter: Bool

    /// With this setting on, SQLite does not look at the views and triggers
    /// that a removed or renamed column breaks, and a renamed table leaves
    /// its old name in the keys and views of others
    /// (https://www.sqlite.org/pragma.html#pragma_legacy_alter_table). Off,
    /// it refuses such a change and names the object. The library of macOS
    /// has it on for every connection (observed with SQLite 3.54.0).
    /// `TableAlteration` puts it back.
    static let checksOthers = "PRAGMA legacy_alter_table = OFF"

    /// Where tables are copied, the settings that takes stand first, and the
    /// check of the foreign keys follows the last copy, while every table
    /// still has its old name. `SQLiteRebuildRun` sends the settings before
    /// the transaction and puts them back.
    func statements(for plan: SchemaChangePlan, dialect: any SQLDialect) throws -> [PlannedStatement] {
        var settings: [PlannedStatement] = []
        var copies: [PlannedStatement] = []
        var statements: [PlannedStatement] = []
        var checks: [PlannedStatement] = []
        let firstBreaking = setsLegacyAlter ? plan.changes.firstIndex(where: Self.canBreakOthers) : nil
        for (place, change) in plan.changes.enumerated() {
            if place == firstBreaking { statements.append(PlannedStatement(sql: Self.checksOthers, changes: [change])) }
            guard case .rebuildTable(let table, let rebuild) = change else {
                let text = try sql(for: change, dialect: dialect)
                statements.append(PlannedStatement(sql: text, risks: plan.risks(of: change), changes: [change]))
                continue
            }
            guard let steps = rebuild.statements(for: table, dialect: dialect) else { throw SchemaChangeNotExpressible(change: change) }
            if settings.isEmpty {
                settings = [TableRebuild.leavesReferences, TableRebuild.leavesNames].map { PlannedStatement(sql: $0, changes: [change]) }
            }
            copies += steps
            for name in rebuild.checkedTables(beside: table) {
                let check = PlannedStatement(sql: TableRebuild.checksKeys(of: name, dialect: dialect), changes: [change])
                if !checks.contains(check) { checks.append(check) }
            }
        }
        return (settings + copies + checks + statements).markingNonTransactional(dialect)
    }

    /// Whether a view or a trigger can use what the change takes away.
    static func canBreakOthers(_ change: SchemaChange) -> Bool {
        switch change {
        case .renameTable, .dropColumn, .renameColumn: true
        default: false
        }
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
        case .alterColumn(_, let old, let new)
            where old.type == new.type && old.defaultValue == new.defaultValue && old.isNullable != new.isNullable:
            // Only SQLite 3.53 and later have it, and the design is compared
            // with that in mind.
            return "\(alter) ALTER COLUMN \(dialect.quoteIdentifier(new.name)) \(new.isNullable ? "DROP" : "SET") NOT NULL"
        case .rebuildTable, .alterColumn, .renameIndex, .addForeignKey, .dropForeignKey, .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint:
            throw SchemaChangeNotExpressible(change: change)
        }
    }
}
